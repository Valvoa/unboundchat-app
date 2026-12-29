// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';
import '../test/helpers/test_database.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/android_browser_action_channel.dart';
import 'package:unboundchat/services/agent/browser/browser_page_agent_script.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';

import 'diagnostic_package_guard.dart';

// Networkless native component test. Uses the plugin's real session view and
// production world channel/engine. This awards no egress or full facade credit.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(requireDiagnosticPackage);
  for (final kind in [
    'same-origin',
    'cross-origin',
    'history',
    'location',
    'slow',
    'press',
    'fill',
    'type-fill',
    'no-receipt',
  ]) {
    testWidgets('Android navigation receipt: $kind', (tester) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final origin = 'http://127.0.0.1:${server.port}';
      final destination = kind == 'cross-origin'
          ? 'http://localhost:${server.port}/arrived'
          : '$origin/arrived';
      final navigationTarget = kind == 'same-origin'
          ? '$destination?fixture_secret=receipt-sentinel#receipt-fragment'
          : destination;
      final serving = server.listen((request) async {
        if (request.uri.path == '/arrived' && kind == 'slow') {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
        request.response.headers.contentType = ContentType.html;
        final control = switch (kind) {
          'no-receipt' => '<button>Go</button>',
          'history' =>
            '<button onclick="history.pushState({}, &quot;&quot;, &quot;/arrived&quot;)">Go</button>',
          'location' =>
            '<button onclick="location.href=\'$navigationTarget\'">Go</button>',
          'press' =>
            '<input aria-label="Go" onkeydown="if(event.key===\'Enter\')location.href=\'$navigationTarget\'">',
          'fill' || 'type-fill' =>
            '<input aria-label="Go" oninput="location.href=\'$navigationTarget\'">',
          _ => '<a href="$navigationTarget">Go</a>',
        };
        request.response.write(
          request.uri.path == '/arrived'
              ? '<!doctype html><title>Arrived</title><button>Fresh</button>'
              : '<!doctype html><title>Source</title>$control',
        );
        await request.response.close();
      });
      final ready = Completer<InAppWebViewController>();
      final loaded = Completer<void>(), arrived = Completer<void>();
      final events = <String>[];
      final engine = _FixtureNavigationEngine();
      final fixture = _AttachedFixtureEngine(engine);
      final database = createTestDatabase();
      final repository = AgentRunRepository(database);
      final run = await repository.createRun(
        query: 'fixture',
        title: 'fixture',
      );
      // Exact local fixture admission at the service seam; no production
      // public-host policy or factory/egress qualification is claimed here.
      final service = AgentBrowserSessionService(
        engine: fixture,
        testUrlPolicy: (value) => BrowserUrlValidation.allowed(
          navigationUri: Uri.parse(value),
          safeUri: Uri.parse(value),
        ),
      );
      final opened = await service.openUrl(
        runId: run.id,
        url: '$origin/source',
      );
      final session = fixture.session;
      final native = AndroidBrowserActionChannel(
        session.id,
        deadline: Duration(seconds: kind == 'no-receipt' ? 2 : 25),
      );
      var attached = false;
      final view = HeadlessInAppWebView(
        initialSettings: browserWebViewSettings(
          TargetPlatform.android,
          persistent: false,
        ),
        initialSize: browserViewport(TargetPlatform.android),
        onWebViewCreated: ready.complete,
        shouldOverrideUrlLoading: (_, action) async {
          events.add('override:${action.request.url?.path}');
          return engine.nativeNavigationOverrideRequested(session.id, action);
        },
        onLoadStart: (_, url) {
          events.add('load_start:${url?.path}');
          if (attached) {
            engine.nativeNavigationStarted(session.id, url: url?.uriValue);
          }
        },
        onUpdateVisitedHistory: (controller, url, _) async {
          events.add('history:${url?.path}');
          if (attached) {
            await engine.nativeVisitedHistoryUpdated(
              session.id,
              controller,
              url,
            );
          }
        },
        onLoadStop: (controller, url) async {
          events.add('load_stop:${url?.path}');
          if (attached) {
            await engine.nativeNavigationLoadStopped(
              session.id,
              controller,
              url,
            );
          }
          if (url?.path == '/source' && !loaded.isCompleted) loaded.complete();
          if (url?.path == '/arrived' && !arrived.isCompleted) {
            arrived.complete();
          }
        },
      );
      addTearDown(() async {
        await service.dispose();
        await engine.dispose();
        await native.close();
        await view.dispose();
        await database.close();
        await serving.cancel();
        await server.close(force: true);
      });
      expect(opened.isSuccess, true);
      await view.run();
      final controller = await ready.future.timeout(
        const Duration(seconds: 15),
      );
      final script = BrowserPageAgentScript(contentWorld: ContentWorld.PAGE);
      await native.bind(
        view.id,
        kind == 'no-receipt'
            // Lose the private action reply without input or a commit. This
            // fixture-only seam exercises the real native/Dart overall deadline.
            ? script.nativeInitializerSource.replaceFirst(
                'var dispatchBrowserAction;',
                'var dispatchBrowserAction=()=>new Promise(()=>{});',
              )
            : script.nativeInitializerSource,
        script.bridgeName,
      );
      expect(native.actionsAvailable, true);
      engine.attachController(
        session,
        controller,
        androidBridge: native,
        ownedView: view,
      );
      attached = true;
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri('$origin/source')),
      );
      await loaded.future.timeout(const Duration(seconds: 15));
      final before = await engine.snapshot(session);
      final target = before.nodes.singleWhere((node) => node.name == 'Go');
      final clock = Stopwatch()..start();
      Map<String, Object?> receipt;
      String? toolDoc, toolUrl;
      if (kind == 'fill') {
        // Fill is an engine operation; the public type tool uses a different
        // input operation. Exercise the full-value input-handler case directly.
        receipt = (await engine.act(
          session,
          BrowserActionRequest(
            doc: before.doc,
            ref: target.ref,
            action: 'fill',
            text: 'go',
          ),
        )).toToolJson();
      } else {
        final name = switch (kind) {
          'press' => 'agent_browser_press',
          'type-fill' => 'agent_browser_type',
          _ => 'agent_browser_click',
        };
        final result =
            await AgentBrowserV2Capability(
              name,
              service,
              repository,
              AgentPermissionService(repository),
            ).execute(
              AgentCapabilityCall(
                run: run,
                name: name,
                arguments: {
                  'session_id': session.id,
                  'ref': target.ref,
                  if (kind == 'press') 'key': 'Enter',
                  if (kind == 'type-fill') ...{'text': 'go', 'clear': true},
                },
                executionScope: AgentCapabilityExecutionScope(
                  runtimeTier: AgentCapabilityTier.agent,
                  advertisedCapabilityNames: {name},
                ),
              ),
            );
        // Retain red evidence even when there is no outcome on an error.
        receipt = result.data['outcome'] is Map
            ? Map<String, Object?>.from(result.data['outcome'] as Map)
            : {'code': result.data['code']};
        toolDoc = result.data['doc'] as String?;
        toolUrl = result.data['url'] as String?;
      }
      clock.stop();
      if (kind != 'history' && kind != 'no-receipt') {
        await arrived.future.timeout(const Duration(seconds: 15));
      }
      final after = await engine.snapshot(session);
      if (kind == 'no-receipt') {
        expect(receipt['code'], 'TIMEOUT');
        expect(after.doc, before.doc);
        expect(after.url.path, '/source');
        expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(1800));
        debugPrint(
          'navigation_fixture kind=no-receipt elapsed_ms=${clock.elapsedMilliseconds} '
          'code=${receipt['code']} same_doc=${after.doc == before.doc}',
        );
        return;
      }
      // The page did reach the fixture, independently of what the tool reported.
      expect(after.url.toString(), navigationTarget);
      binding.reportData = {
        ...?binding.reportData,
        kind: {
          'elapsed_ms': clock.elapsedMilliseconds,
          'events': events,
          'code': receipt['code'],
          'navigated': receipt['navigated'],
          'fresh_doc': after.doc != before.doc,
        },
      };
      debugPrint(
        'navigation_fixture kind=$kind elapsed_ms=${clock.elapsedMilliseconds} '
        'code=${receipt['code']} navigated=${receipt['navigated']} '
        'fresh_doc=${after.doc != before.doc} callbacks=${events.join(',')}',
      );
      expect(receipt['code'], 'OK');
      expect(receipt['url'], destination);
      expect(receipt['navigated'], true);
      expect(after.doc == before.doc, kind == 'history');
      if (kind != 'fill') {
        expect(toolUrl, destination);
        expect(toolDoc, after.doc);
      }
      if (kind != 'history') {
        expect(
          (await engine.act(
            session,
            BrowserActionRequest(
              doc: before.doc,
              ref: target.ref,
              action: 'click',
            ),
          )).code,
          BrowserActionCode.staleRef,
        );
      }
    });
  }
  testWidgets('Android awaits actions and ignores page prototype diversion', (
    tester,
  ) async {
    expect(Platform.isAndroid, isTrue);
    final ready = Completer<InAppWebViewController>();
    var loaded = Completer<void>();
    final view = HeadlessInAppWebView(
      initialSize: browserViewport(TargetPlatform.android),
      initialSettings: browserWebViewSettings(
        TargetPlatform.android,
        persistent: true,
      ),
      onWebViewCreated: ready.complete,
      onLoadStop: (_, url) {
        if (url?.host == 'fixture.invalid' && !loaded.isCompleted) {
          loaded.complete();
        }
      },
    );
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
    );
    final session = BrowserSession.create(
      id: 'android-native-world-probe',
      runId: 1,
      currentUrl: Uri.parse('https://fixture.invalid/'),
    );
    final native = AndroidBrowserActionChannel(session.id);
    addTearDown(() async {
      await engine.dispose();
      await native.close();
      await view.dispose();
    });
    await view.run();
    final controller = await ready.future.timeout(const Duration(seconds: 15));
    final script = BrowserPageAgentScript(contentWorld: ContentWorld.PAGE);
    await native.bind(
      view.id,
      // Test-only instrumentation in the isolated world: count the actual
      // uncached form-analysis block, without invoking page FormData handlers.
      script.nativeInitializerSource.replaceFirst(
        'const fields = form ?',
        "if (form && formCache) document.body.dataset.analysisReads = "
            "String(Number(document.body.dataset.analysisReads || 0) + 1); "
            'const fields = form ?',
      ),
      script.bridgeName,
    );
    expect(
      native.actionsAvailable,
      isTrue,
      reason: 'Run this proof on the owner phone with WebView 153 or newer.',
    );
    engine.attachController(
      session,
      controller,
      androidBridge: native,
      ownedView: view,
    );
    await controller.loadData(
      data: _page,
      baseUrl: WebUri('https://fixture.invalid/'),
    );
    await loaded.future.timeout(const Duration(seconds: 15));

    Future<BrowserActionOutcome> click() async {
      final snapshot = await engine.snapshot(session, interactiveOnly: true);
      final target = snapshot.nodes.singleWhere(
        (node) => node.name == 'Approved',
      );
      return engine.act(
        session,
        BrowserActionRequest(
          doc: snapshot.doc,
          ref: target.ref,
          action: 'click',
          expectRole: 'button',
          expectName: 'Approved',
        ),
      );
    }

    final before = await click();
    expect(before.code, BrowserActionCode.ok);
    await controller.evaluateJavascript(
      source: _tamper,
      contentWorld: ContentWorld.PAGE,
    );
    await controller.evaluateJavascript(
      source: "document.getElementById('approved').click();true",
      contentWorld: ContentWorld.PAGE,
    );
    final diverted = await controller.evaluateJavascript(
      source:
          '[Number(document.body.dataset.approved),Number(document.body.dataset.diverted)]',
      contentWorld: ContentWorld.PAGE,
    );
    expect(diverted, [
      1,
      1,
    ], reason: 'The page-world replacement must divert a page click.');
    await controller.evaluateJavascript(
      source:
          "document.body.dataset.approved='0';document.body.dataset.diverted='0';true",
      contentWorld: ContentWorld.PAGE,
    );
    final after = await click();
    expect(after.code, BrowserActionCode.ok);
    final counts = await controller.evaluateJavascript(
      source:
          '[Number(document.body.dataset.approved),Number(document.body.dataset.diverted)]',
    );
    expect(counts, [1, 0]);
    // Keep refusal evidence separate from input delivery. The target is retained
    // first, then the hostile page changes its paint state before guarded input.
    final guarded = await engine.snapshot(session);
    final guardedTarget = guarded.nodes.singleWhere(
      (node) => node.name == 'Approved',
    );
    for (final covered in [false, true]) {
      await controller.evaluateJavascript(
        source: covered
            ? "document.getElementById('approved').style.visibility='visible';"
                  "const cover=document.createElement('div');cover.id='cover';"
                  "cover.style='position:fixed;inset:0;z-index:99999;background:white';"
                  "document.body.append(cover);true"
            : "document.getElementById('approved').style.visibility='hidden';true",
        contentWorld: ContentWorld.PAGE,
      );
      final refusal = await engine.act(
        session,
        BrowserActionRequest(
          doc: guarded.doc,
          ref: guardedTarget.ref,
          action: 'click',
        ),
      );
      expect(
        refusal.code,
        covered ? BrowserActionCode.covered : BrowserActionCode.notVisible,
      );
      expect(refusal.navigated, false);
      debugPrint(
        'guard_fixture kind=${covered ? 'covered' : 'not-visible'} code=${refusal.code.wireName} navigated=${refusal.navigated}',
      );
    }
    expect((await engine.snapshot(session)).doc, guarded.doc);
    final stale = await engine.act(
      session,
      BrowserActionRequest(
        doc: 'displaced-before-input',
        ref: guardedTarget.ref,
        action: 'click',
      ),
    );
    expect(stale.code, BrowserActionCode.staleRef);
    debugPrint(
      'guard_fixture kind=stale-before-input code=${stale.code.wireName}',
    );
    loaded = Completer<void>();
    await controller.loadData(
      data: _largeFormPage,
      baseUrl: WebUri('https://fixture.invalid/large-form'),
    );
    await loaded.future.timeout(const Duration(seconds: 15));
    final snapshotClock = Stopwatch()..start();
    final large = await engine.snapshot(session, interactiveOnly: true);
    snapshotClock.stop();
    expect(
      large.nodes.where((node) => node.role == 'textbox'),
      hasLength(1000),
    );
    final formReads = await controller.evaluateJavascript(
      source: 'Number(document.body.dataset.formReads)',
      contentWorld: ContentWorld.PAGE,
    );
    expect(
      formReads,
      0,
      reason: 'Snapshot must not fire page formdata handlers.',
    );
    final analysisReads = await controller.evaluateJavascript(
      source: 'Number(document.body.dataset.analysisReads)',
    );
    expect(
      analysisReads,
      1,
      reason: 'Snapshot must analyse a large form once.',
    );
    debugPrint(
      'large_form_analysis count=$analysisReads page_formdata=$formReads',
    );
    binding.reportData = {
      ...?binding.reportData,
      'classification': 'android_native_world_component_only',
      'async_result': after.code.wireName,
      'counts': counts,
      'large_form_fields': 1000,
      'large_form_analysis_count': analysisReads,
      'page_formdata_events': formReads,
      'large_form_snapshot_ms': snapshotClock.elapsedMilliseconds,
      'factory_egress_approval_credit': false,
    };
  });
}

const _page = '''<!doctype html><body data-approved="0" data-diverted="0">
<button id="approved" aria-label="Approved" type="button" style="width:180px;height:80px"
 onclick="document.body.dataset.approved=String(Number(document.body.dataset.approved)+1)">Approved</button>
<button id="diverted" type="button" style="width:180px;height:80px"
 onclick="document.body.dataset.diverted=String(Number(document.body.dataset.diverted)+1)">Diverted</button>
</body>''';
const _tamper = '''const original=HTMLElement.prototype.click;
HTMLElement.prototype.click=function(){
 original.call(this.id==='approved'?document.getElementById('diverted'):this);
};true''';

final _largeFormPage =
    '<!doctype html><title>Large form</title>'
    '<body data-form-reads="0"><form id="large">'
    '${List.generate(1000, (index) => '<input name="field$index" aria-label="Field $index" value="value$index">').join()}'
    '</form><script>'
    'document.getElementById("large").addEventListener("formdata",()=>{'
    'document.body.dataset.formReads=String(Number(document.body.dataset.formReads)+1);'
    '});</script></body>';

// Fixture-only policy seam. Every request is served by this test's local server.
class _FixtureNavigationEngine extends InAppWebViewBrowserSessionEngine {
  _FixtureNavigationEngine() : super.testing(platform: TargetPlatform.android);
  @override
  Future<String?> navigationBlockError(
    Uri url, {
    required bool isMainFrame,
    bool initialDocument = false,
  }) async =>
      url.scheme == 'http' && {'127.0.0.1', 'localhost'}.contains(url.host)
      ? null
      : super.navigationBlockError(
          url,
          isMainFrame: isMainFrame,
          initialDocument: initialDocument,
        );
}

// Only initial creation is replaced. Actions, observations, native receipts,
// service ownership and public capability mapping execute production code.
class _AttachedFixtureEngine extends Fake
    implements
        BrowserSessionEngine,
        BrowserAxSessionEngine,
        BrowserActionAvailabilityEngine {
  _AttachedFixtureEngine(this.engine);
  final InAppWebViewBrowserSessionEngine engine;
  late BrowserSession session;
  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    session = BrowserSession.create(
      id: sessionId,
      runId: runId,
      currentUrl: url,
    );
    return BrowserNavigationResult.completed(session: session);
  }

  @override
  bool? pageActionsAvailable(String id) => engine.pageActionsAvailable(id);
  @override
  Future<BrowserAxSnapshot> snapshot(
    BrowserSession session, {
    int? sinceRev,
    String? scopeRef,
    bool interactiveOnly = false,
    int maxChars = 12000,
    int offset = 0,
  }) => engine.snapshot(
    session,
    sinceRev: sinceRev,
    scopeRef: scopeRef,
    interactiveOnly: interactiveOnly,
    maxChars: maxChars,
    offset: offset,
  );
  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) => engine.act(session, request);
  @override
  Future<BrowserEffectClassification> classifyEffect(
    BrowserSession session,
    String ref,
    String action, {
    String? key,
  }) => engine.classifyEffect(session, ref, action, key: key);
  @override
  Future<void> closeSession(String id) => engine.closeSession(id);
}
