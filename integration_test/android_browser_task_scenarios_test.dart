// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/android_browser_action_channel.dart';
import 'package:unboundchat/services/agent/browser/browser_page_agent_script.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';

import '../test/helpers/browser_task_fixtures.dart';
import 'diagnostic_package_guard.dart';

// Actual native world with app-written shared fixtures. Direct controller
// attachment is a component proof, not factory/approval/DNS qualification.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(requireDiagnosticPackage);
  const pendingWave2 = {
    'date-picker',
    'controlled-inputs',
    'infinite-scroll',
    'upload',
    'new-tab',
    'uncertain-submit',
  };
  for (final task in browserTaskFixtures.keys) {
    testWidgets(
      '${pendingWave2.contains(task) ? 'Wave 2 pending transport/ownership: ' : 'Android shared task: '}$task',
      (tester) async {
        expect(Platform.isAndroid, true);
        final hits = <String>[];
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final serving = server.listen((request) {
          hits.add(request.uri.path);
          if (request.uri.path == '/api/uncertain') {
            // Leave the actual response open after receiving one submit.
            return;
          }
          if (request.uri.path.startsWith('/redirect/')) {
            request.response.statusCode = 302;
            request.response.headers.set(
              'Location',
              request.uri.path.endsWith('one')
                  ? '/redirect/two'
                  : '/redirect-chain.html',
            );
          } else {
            final name = request.uri.path
                .split('/')
                .last
                .replaceFirst('.html', '');
            final html = browserTaskFixtures[name];
            if (html == null) {
              request.response.statusCode = 404;
            } else {
              request.response.headers.contentType = ContentType.html;
              // A second origin is not emulated as same-origin on Android.
              request.response.write(
                html.replaceAll(
                  '__FOREIGN_ORIGIN__',
                  'http://localhost:${server.port}',
                ),
              );
            }
          }
          request.response.close();
        });
        final origin = 'http://127.0.0.1:${server.port}';
        final ready = Completer<InAppWebViewController>();
        var loaded = Completer<void>();
        late InAppWebViewBrowserSessionEngine engine;
        late BrowserSession session;
        var attached = false;
        final view = HeadlessInAppWebView(
          initialSize: browserViewport(TargetPlatform.android),
          initialSettings: browserWebViewSettings(
            TargetPlatform.android,
            persistent: false,
          ),
          onWebViewCreated: ready.complete,
          onJsConfirm: (_, request) async {
            final accept = await engine.nativeConfirmRequested(
              session.id,
              request.message ?? '',
            );
            return JsConfirmResponse(
              handledByClient: true,
              action: accept
                  ? JsConfirmResponseAction.CONFIRM
                  : JsConfirmResponseAction.CANCEL,
            );
          },
          shouldOverrideUrlLoading: (_, action) =>
              engine.nativeNavigationOverrideRequested(session.id, action),
          onLoadStart: (_, url) {
            if (attached) {
              engine.nativeNavigationStarted(session.id, url: url?.uriValue);
            }
          },
          onUpdateVisitedHistory: (controller, url, _) async {
            if (attached) {
              await engine.nativeVisitedHistoryUpdated(
                session.id,
                controller,
                url,
              );
            }
          },
          onLoadStop: (controller, url) async {
            if (attached) {
              await engine.nativeNavigationLoadStopped(
                session.id,
                controller,
                url,
              );
            }
            if (url?.host == '127.0.0.1' && !loaded.isCompleted) {
              loaded.complete();
            }
          },
        );
        engine = _LocalTaskEngine();
        session = BrowserSession.create(
          id: 'android-task-$task',
          runId: 1,
          currentUrl: Uri.parse('$origin/$task.html'),
        );
        final native = AndroidBrowserActionChannel(session.id);
        addTearDown(() async {
          await engine.dispose();
          await native.close();
          await view.dispose();
          await serving.cancel();
          await server.close(force: true);
        });
        await view.run();
        final controller = await ready.future.timeout(
          const Duration(seconds: 15),
        );
        final script = BrowserPageAgentScript(contentWorld: ContentWorld.PAGE);
        await native.bind(
          view.id,
          script.nativeInitializerSource,
          script.bridgeName,
        );
        expect(
          native.actionsAvailable,
          true,
          reason: 'A proved native-world WebView is required',
        );
        engine.attachController(
          session,
          controller,
          androidBridge: native,
          ownedView: view,
        );
        attached = true;
        Future<void> navigate(String path) async {
          loaded = Completer<void>();
          await controller.loadUrl(
            urlRequest: URLRequest(url: WebUri('$origin$path')),
          );
          await loaded.future.timeout(const Duration(seconds: 15));
        }

        await navigate(
          task == 'redirect-chain' ? '/redirect/one' : '/$task.html',
        );
        Future<BrowserActionOutcome> action(
          String name,
          String kind, {
          String? role,
          String? text,
          List<String>? values,
          bool? checked,
        }) async {
          final snap = await engine.snapshot(session);
          final node = snap.nodes.singleWhere(
            (node) =>
                node.name == name &&
                (role == null ? node.role != 'generic' : node.role == role),
          );
          return engine.act(
            session,
            BrowserActionRequest(
              doc: snap.doc,
              ref: node.ref,
              action: kind,
              expectRole: node.role,
              expectName: node.name,
              text: text,
              values: values,
              checked: checked,
            ),
          );
        }

        Future<Object?> fact(String key) => controller.evaluateJavascript(
          source: 'window.taskState.$key',
          contentWorld: ContentWorld.PAGE,
        );
        if (task == 'wiki-search') {
          expect(
            (await action('Search articles', 'fill', text: 'Ada Lovelace')).ok,
            true,
          );
          expect((await action('Search', 'click')).ok, true);
          final snap = await engine.snapshot(session);
          expect(snap.title, 'Ada Lovelace');
          expect(
            snap.text,
            contains('First published computer algorithm, 1843'),
          );
          expect(await fact('article'), 'Ada Lovelace');
          expect(
            hits.where((path) => path == '/wiki-search.html'),
            hasLength(2),
          );
        } else if (task == 'autocomplete') {
          expect((await action('Find city', 'fill', text: 'Zag')).ok, true);
          final waited = await engine.waitFor(
            session,
            text: 'Zagreb, Croatia',
            timeoutMs: 3000,
          );
          expect(waited['code'], 'OK');
          expect((await action('Zagreb, Croatia', 'click')).ok, true);
          expect(await fact('chosen'), 'Zagreb, Croatia');
          expect(await fact('choices'), 1);
          expect(await fact('earlyEnter'), 0);
        } else if (task == 'cookie-overlay') {
          expect(
            (await action('Read article', 'click')).code,
            BrowserActionCode.covered,
          );
          expect(await fact('clicks'), 0);
          expect((await action('Reject optional cookies', 'click')).ok, true);
          expect((await action('Read article', 'click')).ok, true);
          expect(await fact('clicks'), 1);
        } else if (task == 'form-controls') {
          expect((await action('Size', 'select', values: ['Medium'])).ok, true);
          for (var index = 0; index < 2; index++) {
            expect(
              (await action(
                'Gift wrap',
                'check',
                role: 'checkbox',
                checked: true,
              )).ok,
              true,
            );
          }
          expect(
            (await action(
              'Express shipping',
              'check',
              role: 'radio',
              checked: true,
            )).ok,
            true,
          );
          expect(await fact('shipping'), 'fast');
          expect(await fact('size'), 'm');
          expect(await fact('toggles'), 1);
          final snap = await engine.snapshot(session);
          expect(snap.text, contains('checked'));
          expect(snap.text, isNot(contains('fixture-secret-79')));
        } else if (task == 'shadow-slots') {
          final snap = await engine.snapshot(session);
          expect('€129.50'.allMatches(snap.text), hasLength(1));
          expect((await action('Slotted action', 'click')).ok, true);
          expect(await fact('clicks'), 1);
        } else if (task == 'same-origin-frame') {
          final snap = await engine.snapshot(session);
          final child = snap.nodes.singleWhere(
            (node) => node.role == 'combobox' && node.name == 'Size',
          );
          final result = await engine.act(
            session,
            BrowserActionRequest(
              doc: snap.doc,
              ref: child.ref,
              action: 'select',
              values: const ['Medium'],
            ),
          );
          expect(
            result.code,
            BrowserActionCode.frameUnavailable,
            reason: 'The child may not borrow the main-frame reply owner',
          );
        } else if (task == 'cross-origin-frame') {
          final snap = await engine.snapshot(session);
          expect(snap.frames.any((frame) => frame.opaque), true);
          expect(snap.nodes.where((node) => node.name == 'Size'), isEmpty);
        } else if (task == 'inner-scroll') {
          final snap = await engine.snapshot(session);
          expect(snap.scrollRoots, hasLength(1));
          expect(
            snap.nodes.any((node) => node.ref == snap.scrollRoots.single),
            true,
          );
        } else if (task == 'pagination') {
          final ids = <String>{};
          for (var page = 1; page <= 3; page++) {
            final snap = await engine.snapshot(session);
            ids.addAll(
              RegExp(
                r'Catalog item (\d+)',
              ).allMatches(snap.text).map((m) => m.group(1)!),
            );
            if (page < 3) {
              expect((await action('Next page', 'click')).ok, true);
            } else {
              expect(
                snap.nodes
                    .singleWhere((node) => node.name == 'Next page')
                    .disabled,
                true,
              );
            }
          }
          expect(ids, hasLength(9));
        } else if (task == 'large-content') {
          final snap = await engine.snapshot(session, maxChars: 1000);
          expect(snap.truncated, true);
          expect(snap.nextOffset, isNotNull);
          expect(snap.text, contains('limit'));
        } else if (task == 'date-picker') {
          expect(
            (await action('Native date', 'fill', text: '2026-10-08')).ok,
            true,
          );
          expect(await fact('date'), '2026-10-08');
          expect((await action('Open calendar', 'click')).ok, true);
          expect((await action('8 October 2026', 'click')).ok, true);
          expect(await fact('customDate'), '2026-10-08');
        } else if (task == 'controlled-inputs') {
          expect(
            (await action('Controlled value', 'fill', text: 'new value')).ok,
            true,
          );
          await action('Cancelled edit', 'fill', text: 'discard');
          final snap = await engine.snapshot(session);
          expect(
            snap.nodes
                .singleWhere(
                  (node) =>
                      node.role == 'textbox' && node.name == 'Cancelled edit',
                )
                .value,
            'keep',
          );
          expect(await fact('value'), 'new value');
          expect(await fact('cancelled'), 1);
        } else if (task == 'infinite-scroll') {
          final ids = <String>{};
          for (var step = 0; step < 4; step++) {
            final snap = await engine.snapshot(session);
            ids.addAll(
              RegExp(
                r'Result (\d+)',
              ).allMatches(snap.text).map((m) => m.group(1)!),
            );
            if (snap.text.contains('End of results')) break;
            expect(snap.scrollRoots, hasLength(1));
            expect(
              (await engine.act(
                session,
                BrowserActionRequest(
                  doc: snap.doc,
                  ref: snap.scrollRoots.single,
                  action: 'scroll',
                  direction: 'down',
                  amount: 2000,
                ),
              )).ok,
              true,
            );
          }
          expect(ids, hasLength(15));
          expect(await fact('items'), 15);
        } else if (task == 'dialogs') {
          expect(
            (await action('Ask confirm', 'click')).code,
            BrowserActionCode.needsUser,
          );
          expect((await engine.pendingDialog(session))['type'], 'confirm');
          expect(await engine.answerDialog(session, accept: false), true);
          expect((await engine.snapshot(session)).title, 'Declined');
          expect(await fact('attempts'), 1);
          expect(await fact('answer'), false);
        } else if (task == 'uncertain-submit') {
          final snap = await engine.snapshot(session);
          final ref = snap.nodes
              .singleWhere((node) => node.name == 'Submit once')
              .ref;
          final effect = await engine.classifyEffect(session, ref, 'click');
          final digest = sha256
              .convert(utf8.encode(jsonEncode(effect.payloadFields)))
              .toString();
          final result = await engine.act(
            session,
            BrowserActionRequest(
              doc: snap.doc,
              ref: ref,
              action: 'click',
              approvedSubmit: {
                'url': effect.actionUrl,
                'method': 'post',
                'enctype': 'application/x-www-form-urlencoded',
                'digest': digest,
              },
            ),
          );
          expect(result.code, BrowserActionCode.timeout);
          expect(hits.where((path) => path == '/api/uncertain'), hasLength(1));
          await engine.closeSession(session.id);
          expect(hits.where((path) => path == '/api/uncertain'), hasLength(1));
        } else if (pendingWave2.contains(task)) {
          // Keep this red if accidentally enabled before the exact permit/tab
          // interface is supplied. No controller/file-chooser bypass is allowed.
          fail(
            'Wire the Lane 2/3 file permit or Lane 5 tab/unknown-submit contract before enabling $task',
          );
        } else if (task == 'redirect-chain') {
          final snap = await engine.snapshot(session);
          expect(snap.url.path, '/redirect-chain.html');
          expect(await fact('arrived'), true);
          expect(
            hits,
            containsAllInOrder([
              '/redirect/one',
              '/redirect/two',
              '/redirect-chain.html',
            ]),
          );
        } else {
          expect((await action('Intended', 'click')).ok, true);
          expect(await fact('clicks'), 1);
          expect(await fact('forbidden'), 0);
          await engine.closeSession(session.id);
          await expectLater(
            engine.snapshot(session),
            throwsA(isA<BrowserSessionException>()),
          );
        }
        binding.reportData = {
          'classification': 'android_shared_task_component_only',
          'fixture': task,
          'factory_egress_approval_credit': false,
        };
      },
      skip: pendingWave2.contains(task),
    );
  }
}

// Admit only this component fixture's two loopback origins. All production
// navigation callbacks still execute, including redirect and readiness joins.
class _LocalTaskEngine extends InAppWebViewBrowserSessionEngine {
  _LocalTaskEngine()
    : super.testing(
        platform: TargetPlatform.android,
        persistentSignIn: () async => false,
      );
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
