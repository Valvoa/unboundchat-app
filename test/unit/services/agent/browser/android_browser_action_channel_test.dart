// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/failure_diagnosis.dart';
import 'package:mocktail/mocktail.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/browser/android_browser_action_channel.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

class _Controller extends Mock implements InAppWebViewController {}

class _Headless extends Mock implements HeadlessInAppWebView {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    registerFallbackValue(ContentWorld.PAGE);
    registerFallbackValue(URLRequest(url: WebUri("https://example.com/")));
  });
  const channel = MethodChannel('unboundchat/android_browser_actions');
  final calls = <MethodCall>[];
  var supported = true;
  Completer<Object?>? reply;
  PlatformException? nativeFailure;
  bool rejectClose = false;
  bool rendererAlive = true;
  Completer<bool>? probeReply;
  bool validateIdentity = false;
  String? bindFailure;
  String? rawReply;
  final failures = <String>[];
  setUp(() {
    calls.clear();
    supported = true;
    reply = null;
    nativeFailure = null;
    rejectClose = false;
    rendererAlive = true;
    probeReply = null;
    validateIdentity = false;
    bindFailure = null;
    rawReply = null;
    failures.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'bind') {
            if (bindFailure != null) {
              throw PlatformException(code: bindFailure!);
            }
            return supported;
          }
          if (call.method == 'probe') {
            return probeReply?.future ?? rendererAlive;
          }
          if (call.method == 'call') {
            if (rawReply != null) return rawReply;
            if (failures.isNotEmpty) {
              throw PlatformException(code: failures.removeAt(0));
            }
            if (validateIdentity) {
              final args = (call.arguments as Map)['args'] as Map;
              final stale =
                  args['doc'] != 'a' * 32 ||
                  args['ref'] != 'e1' ||
                  (args['approvedSubmit'] as Map?)?['digest'] != 'retained';
              return jsonEncode({
                'code': stale ? 'STALE_REF' : 'OK',
                'beforeRev': 1,
                'afterRev': stale ? 1 : 2,
                'url': 'https://example.com/',
                'navigated': false,
                'changedRefs': <String>[],
              });
            }
            if (nativeFailure != null) throw nativeFailure!;
            return jsonEncode(
              await (reply?.future ?? Future.value({'code': 'OK'})),
            );
          }
          if (call.method == 'close' && rejectClose) {
            throw PlatformException(code: 'cleanup_refused');
          }
          return null;
        });
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  test('native execution paths supply fixed reasons without payloads', () {
    final source = File(
      'android/app/src/main/kotlin/com/marko/unboundchat/browser/AndroidBrowserActionChannel.kt',
    ).readAsStringSync();
    expect(
      source,
      contains(
        'if (data.has("error")) owner.finishError(owner.executionFailureCode(), nativeReason = "promise_rejected")',
      ),
    );
    expect(
      source,
      contains(
        'override fun onError(error: JavaScriptExecutionException) { owner.finishError(owner.executionFailureCode(), nativeReason = "execution_callback") }',
      ),
    );
    expect(
      source,
      contains(
        '} catch (error: Exception) {\n                owner.finishError(owner.executionFailureCode(), nativeReason = "execution_throw")',
      ),
    );
    expect(
      source,
      contains(
        'result.error(code, null, nativeReason?.let { mapOf("nativeReason" to it) })',
      ),
    );
    expect(source, contains('"nativeReason" to "platform_unclassified"'));
  });

  for (final reason in [
    'promise_rejected',
    'execution_callback',
    'execution_throw',
    'platform_unclassified',
    'PRIVATE_SENTINEL',
    '',
  ]) {
    test(
      'native reason $reason is allowlisted and reported once through engine',
      () async {
        final lines = <String>[];
        AppLogger.instance.installBreadcrumbSink((
          event, {
          category,
          type,
          data,
        }) {
          lines.add('event=$event $data');
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);
        final bridge = AndroidBrowserActionChannel('private-session');
        await bridge.bind('private-view', 'PRIVATE_SCRIPT', 'private-key');
        final engine = InAppWebViewBrowserSessionEngine.testing(
          platform: TargetPlatform.android,
        );
        final session = BrowserSession.create(
          id: bridge.sessionId,
          runId: 1,
          currentUrl: Uri.parse('https://private.test/PRIVATE_URL'),
        );
        engine.attachController(session, _Controller(), androidBridge: bridge);
        addTearDown(engine.dispose);
        nativeFailure = PlatformException(
          code: 'browser_native_failure',
          message: 'PRIVATE_MESSAGE',
          details: {
            'nativeReason': reason,
            'stage': 'call',
            'nativeType': 'IllegalStateException',
            'script': 'PRIVATE_SCRIPT',
          },
        );
        await expectLater(
          engine.extract(session),
          throwsA(isA<BrowserNativeException>()),
        );
        final terminal = lines
            .where(
              (line) => line.contains('event=agent.browser_native_call.failed'),
            )
            .toList();
        expect(terminal, hasLength(1));
        final expected = reason.isEmpty || reason == 'PRIVATE_SENTINEL'
            ? 'platform_unclassified'
            : reason;
        expect(terminal.single, contains('nativeReason: $expected'));
        expect(terminal.single, contains('nativeCause: illegal_state'));
        expect(terminal.single, contains('stage: call'));
        expect(terminal.single, contains('operation: extract'));
        expect(
          lines.where(
            (line) => line.contains('errorCode: browser_native_failure'),
          ),
          hasLength(1),
        );
        expect(lines.join(), isNot(contains('PRIVATE_')));
        await bridge.close();
      },
    );
  }
  test('missing native reason defaults to platform_unclassified', () {
    final error = BrowserNativeException(
      PlatformException(code: 'unknown', message: 'PRIVATE_MESSAGE'),
    );
    expect(error.fields['nativeReason']?.encoded, 'platform_unclassified');
  });

  for (final code in [
    'browser_native_boundary_unavailable',
    'browser_native_session_missing',
    'browser_native_invalid_request',
    'browser_native_queue_full',
    AppErrorCode.browserNativeDocumentNotReady,
    'browser_native_document_changed',
    'browser_native_action_unknown',
    'browser_native_reply_invalid',
    'browser_native_cancelled',
    'browser_native_failure',
    'future_native_refusal',
  ]) {
    test(
      'native $code has the expected code in logs and fault classification',
      () async {
        final expectedCode = code == 'future_native_refusal'
            ? 'browser_native_failure'
            : code;
        final expectedFaultCode =
            code == AppErrorCode.browserNativeDocumentNotReady
            ? AgentFaultCode.causeUnmapped
            : expectedCode;
        final lines = <String>[];
        AppLogger.instance.installBreadcrumbSink((
          event, {
          category,
          type,
          data,
        }) {
          lines.add(
            'event=$event ${data?.entries.map((e) => '${e.key}=${e.value}').join(' ')}',
          );
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);
        final bridge = AndroidBrowserActionChannel('coded-failure');
        await bridge.bind('view', 'script', 'key');
        nativeFailure = PlatformException(
          code: code,
          message: 'https://private.test/secret',
          details: 'private page content',
        );
        Object? caught;
        try {
          await bridge.call('snapshot', {});
        } on Object catch (error) {
          caught = error;
        }
        expect(caught, isA<LoggableError>());
        expect((caught as LoggableError).errorCode, expectedCode);
        expect(AgentFaultClassifier.exception(caught).code, expectedFaultCode);
        expect(
          AgentFaultClassifier.result({
            'status': 'failed',
            'error_code': expectedCode,
          })?.code,
          expectedFaultCode,
        );
        final log = lines.join('\n');
        expect(log, contains('platformCode=$code'));
        expect(log, contains('errorCode=$expectedCode'));
        expect(log, contains('event=agent.browser_native_call.started'));
        expect(
          log,
          contains(
            code == 'browser_native_cancelled'
                ? 'event=agent.browser_native_call.cancelled'
                : 'event=agent.browser_native_call.failed',
          ),
        );

        expect(log, contains('sessionRef='));
        expect(log, contains('operationRef='));
        expect(log, isNot(contains('coded-failure')));
        expect(log, isNot(contains('private')));
        await bridge.close();
      },
    );
  }

  test('private input receipts follow guarded complete input only', () async {
    final result = await Process.run('node', [
      'test/unit/services/agent/browser/android_page_agent_fixture.mjs',
      'input-receipts',
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  });

  test(
    'native startup waits for ready without retiring an undispatched call',
    () {
      final source = File(
        'android/app/src/main/kotlin/com/marko/unboundchat/browser/AndroidBrowserActionChannel.kt',
      ).readAsStringSync();
      final noReply = source.split('if (source == null) {')[1].split('}').first;
      expect(noReply, isNot(contains('finishError')));
      expect(source, contains('it.owner.displacedBy(next)'));
      expect(
        source,
        contains('it.owner.navigationResult(next, data.getString("url"))'),
      );
      expect(source, contains('data.opt("sequence"), owner.sequence'));
      expect(source, contains('owner.owner.receiveInput('));
      expect(
        source,
        contains('owner.owner.awaitsNavigation(value.optString("code"))'),
      );
    },
  );

  test(
    'close then open creates a fresh native owner and accepts its reads',
    () async {
      final lines = <String>[];
      AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
        lines.add('event=$event');
      });
      addTearDown(AppLogger.instance.clearBreadcrumbSink);
      var views = 0;
      late InAppWebViewBrowserSessionEngine engine;
      final viewControllers = <_Controller>[];
      engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        persistentSignIn: () async => true,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        headlessViewFactory: () {
          final view = _Headless(), controller = _Controller();
          viewControllers.add(controller);
          when(() => view.id).thenReturn('view-${++views}');
          when(() => view.webViewController).thenReturn(controller);
          when(() => view.run()).thenAnswer((_) async {});
          when(() => view.dispose()).thenAnswer((_) async {});
          when(
            () => controller.getUrl(),
          ).thenAnswer((_) async => WebUri('https://example.com/'));
          when(() => controller.canGoBack()).thenAnswer((_) async => false);
          when(() => controller.canGoForward()).thenAnswer((_) async => false);
          when(
            () => controller.loadUrl(urlRequest: any(named: 'urlRequest')),
          ).thenAnswer(
            (_) async => engine.nativeNavigationCompleted('reopened'),
          );
          return view;
        },
      );
      addTearDown(engine.dispose);
      Future<BrowserNavigationResult> open() => engine.openUrl(
        sessionId: 'reopened',
        runId: 1,
        url: Uri.parse('https://example.com/'),
      );
      expect((await open()).isSuccess, isTrue);
      await engine.closeSession('reopened');
      final reopened = await open();
      expect(reopened.isSuccess, isTrue);
      expect(views, 2);
      reply = Completer<Object?>()..complete({'text': 'New owner'});
      expect((await engine.extract(reopened.session!))['text'], 'New owner');
      expect(lines, contains('event=agent.browser_native_call.started'));
      expect(lines, contains('event=agent.browser_native_call.ok'));
      expect(calls.map((call) => call.method), [
        'bind',
        'close',
        'bind',
        'call',
      ]);
      verifyNever(
        () => viewControllers.first.evaluateJavascript(
          source: any(named: 'source'),
          contentWorld: any(named: 'contentWorld'),
        ),
      );
    },
  );

  test('native timeout logs its code as an unknown outcome', () async {
    final lines = <String>[];
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      lines.add(
        'event=$event ${data?.entries.map((e) => '${e.key}=${e.value}').join(' ')}',
      );
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    final bridge = AndroidBrowserActionChannel('timeout-diagnostic');
    await bridge.bind('view', 'script', 'key');
    nativeFailure = PlatformException(code: 'browser_native_action_timeout');
    await expectLater(
      bridge.call('act', {}),
      throwsA(
        isA<TimeoutException>()
            .having(failureIsTimedOut, 'shared timeout diagnosis', isTrue)
            .having(
              (error) => AgentFaultClassifier.exception(error).code,
              'native timeout classification',
              'browser_native_action_timeout',
            ),
      ),
    );
    expect(
      lines.join('\n'),
      contains('event=agent.browser_native_call.timed_out'),
    );
    expect(
      lines.join('\n'),
      contains('platformCode=browser_native_action_timeout'),
    );
    expect(
      lines.join('\n'),
      isNot(contains('event=agent.browser_native_call.failed')),
    );
    await bridge.close();
  });

  test('boundary refusal logs only allowlisted native cause metadata', () async {
    final lines = <String>[];
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      lines.add(
        'event=$event ${data?.entries.map((e) => '${e.key}=${e.value}').join(' ')}',
      );
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    final bridge = AndroidBrowserActionChannel('native-stage');
    await bridge.bind('view', 'script', 'key');
    nativeFailure = PlatformException(
      code: 'browser_native_boundary_unavailable',
      message: 'private URL',
      details: {
        'stage': 'call',
        'nativeType': 'IllegalStateException',
        'page': 'private page content',
      },
    );
    await expectLater(
      bridge.call('snapshot', {}),
      throwsA(isA<LoggableError>()),
    );
    expect(lines.join('\n'), contains('stage=call'));
    expect(lines.join('\n'), contains('nativeCause=illegal_state'));
    expect(lines.join('\n'), isNot(contains('private')));
    await bridge.close();
  });

  test(
    'exhausted readiness retries preserve the native refusal code',
    () async {
      final bridge = AndroidBrowserActionChannel('not-ready');
      await bridge.bind('view', 'script', 'key');
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(id: bridge.sessionId, runId: 1);
      engine.attachController(session, _Controller(), androidBridge: bridge);
      addTearDown(engine.dispose);
      nativeFailure = PlatformException(
        code: 'browser_native_document_not_ready',
      );
      await expectLater(
        engine.extract(session),
        throwsA(
          isA<BrowserNativeException>().having(
            (e) => e.errorCode,
            'code',
            'browser_native_document_not_ready',
          ),
        ),
      );
      expect(calls.where((call) => call.method == 'call'), hasLength(13));
    },
  );

  for (final (type, code) in [
    ('browser_session_busy', 'agent_browser_session_busy'),
    ('browser_session_not_found', 'agent_browser_session_not_found'),
    (
      'browser_page_bridge_unavailable',
      'agent_browser_page_bridge_unavailable',
    ),
  ]) {
    test(
      'browser admission/read refusal $type has a stable classification',
      () {
        expect(
          AgentFaultClassifier.result({
            'status': 'failed',
            'error_type': type,
          })?.code,
          code,
        );
      },
    );
  }

  test('missing native registration degrades binding to read-only', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (_) async => throw MissingPluginException(),
        );
    final bridge = AndroidBrowserActionChannel('missing-channel');
    await bridge.bind('view', 'script', 'key');
    expect(bridge.actionsAvailable, isFalse);
    await bridge.close();
  });

  test('closed or missing session has no provider update hint', () async {
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
    );
    addTearDown(engine.dispose);
    expect(engine.pageActionsAvailable('missing'), isNull);
    final session = BrowserSession.create(id: 'closed', runId: 1);
    engine.attachController(session, _Controller());
    await engine.closeSession(session.id);
    expect(engine.pageActionsAvailable(session.id), isNull);
  });

  test(
    'native binding failure still opens and reads a fresh engine session',
    () async {
      bindFailure = 'browser_native_boundary_unavailable';
      final view = _Headless(), controller = _Controller();
      when(() => view.id).thenReturn('native-view');
      when(() => view.webViewController).thenReturn(controller);
      when(() => view.run()).thenAnswer((_) async {});
      when(() => view.dispose()).thenAnswer((_) async {});
      when(
        () => controller.getUrl(),
      ).thenAnswer((_) async => WebUri('https://example.com/'));
      when(() => controller.canGoBack()).thenAnswer((_) async => false);
      when(() => controller.canGoForward()).thenAnswer((_) async => false);
      when(
        () => controller.evaluateJavascript(
          source: any(named: 'source'),
          contentWorld: any(named: 'contentWorld'),
        ),
      ).thenAnswer((_) async => {'text': 'Fresh readable page'});
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        headlessViewFactory: () => view,
        persistentSignIn: () async => true,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      addTearDown(engine.dispose);
      when(
        () => controller.loadUrl(urlRequest: any(named: 'urlRequest')),
      ).thenAnswer((_) async {
        engine.nativeNavigationCompleted('fresh');
      });
      final opened = await engine.openUrl(
        sessionId: 'fresh',
        runId: 1,
        url: Uri.parse('https://example.com/'),
      );
      expect(opened.isSuccess, true);
      expect(
        (await engine.extract(opened.session!))['text'],
        'Fresh readable page',
      );
      expect(engine.pageActionsAvailable('fresh'), false);
      expect(
        engine.pageActionsUnavailableReason('fresh'),
        'browser_page_bridge_unavailable',
      );
      expect(calls.where((c) => c.method == 'bind'), hasLength(1));
      expect(calls.where((c) => c.method == 'call'), isEmpty);
    },
  );

  test('foreground and scheduled engines share registration and teardown', () {
    const root = 'android/app/src/main/kotlin/com/marko/unboundchat';
    final foreground = File(
      '$root/StreamingEngineHolder.kt',
    ).readAsStringSync();
    final activity = File('$root/MainActivity.kt').readAsStringSync();
    final scheduled = File(
      '$root/schedule/AgentScheduleWorker.kt',
    ).readAsStringSync();
    final helper = File(
      '$root/browser/BrowserActionRegistration.kt',
    ).readAsStringSync();
    expect(foreground, contains('BrowserActionRegistration.register(engine)'));
    expect(
      activity,
      contains('override fun shouldDestroyEngineWithHost(): Boolean = false'),
    );
    expect(activity, isNot(contains('BrowserActionRegistration.unregister')));
    expect(foreground, contains('engine.destroy()'));
    expect(scheduled, contains('BrowserActionRegistration.register(created)'));
    expect(helper, contains('onDetachedFromEngine'));
    expect(helper, contains('channel?.dispose()'));
    expect(scheduled, contains('original.destroy()'));
  });

  for (final failure in [
    'browser_native_boundary_unavailable',
    'plugin_internals_changed',
  ]) {
    test('bind $failure leaves reads working without an update hint', () async {
      bindFailure = failure;
      final bridge = AndroidBrowserActionChannel(failure);
      await bridge.bind('view', 'script', 'key');
      final controller = _Controller();
      when(
        () => controller.evaluateJavascript(
          source: any(named: 'source'),
          contentWorld: any(named: 'contentWorld'),
        ),
      ).thenAnswer((_) async => {'text': 'Readable'});
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(id: failure, runId: 1);
      engine.attachController(session, controller, androidBridge: bridge);
      addTearDown(engine.dispose);
      expect(engine.pageActionsAvailable(session.id), false);
      expect(
        engine.pageActionsUnavailableReason(session.id),
        'browser_page_bridge_unavailable',
      );
      expect((await engine.extract(session))['text'], 'Readable');
      await expectLater(
        engine.act(
          session,
          BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
        ),
        throwsA(
          isA<BrowserSessionException>().having(
            (e) => e.errorType,
            'binding failure',
            'browser_page_bridge_unavailable',
          ),
        ),
      );
      expect(calls.where((c) => c.method == 'call'), isEmpty);
    });
  }

  test(
    'dead renderer read timeout closes the engine and releases the cookie lease',
    () async {
      final bridge = AndroidBrowserActionChannel(
        'read-timeout',
        deadline: const Duration(milliseconds: 10),
      );
      await bridge.bind('view', 'script', 'key');
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(id: bridge.sessionId, runId: 1);
      engine.attachController(session, _Controller(), androidBridge: bridge);
      addTearDown(engine.dispose);
      reply = Completer<Object?>();
      rendererAlive = false;
      await expectLater(
        engine.extract(session),
        throwsA(isA<TimeoutException>()),
      );
      expect(engine.pageActionsAvailable(session.id), isNull);
      final next = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      addTearDown(next.dispose);
      next.attachController(
        BrowserSession.create(id: 'after-read-timeout', runId: 2),
        _Controller(),
      );
      expect(calls.where((c) => c.method == 'close'), hasLength(1));
      reply!.complete({'text': 'late'});
    },
  );

  test('snapshot timeout keeps a responding engine session alive', () async {
    final bridge = AndroidBrowserActionChannel(
      'healthy-read',
      deadline: const Duration(milliseconds: 10),
    );
    await bridge.bind('view', 'script', 'key');
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
    );
    final session = BrowserSession.create(id: bridge.sessionId, runId: 1);
    engine.attachController(session, _Controller(), androidBridge: bridge);
    addTearDown(engine.dispose);
    reply = Completer<Object?>();
    await expectLater(
      engine.snapshot(session),
      throwsA(
        isA<BrowserSessionException>().having(
          (e) => e.status,
          'unknown timeout',
          BrowserNavigationStatus.timedOut,
        ),
      ),
    );
    expect(engine.pageActionsAvailable(session.id), isTrue);
    expect(calls.where((c) => c.method == 'cancel'), hasLength(1));
    expect(calls.where((c) => c.method == 'probe'), hasLength(1));
    expect(calls.where((c) => c.method == 'close'), isEmpty);
    reply!.complete({'text': 'Still alive'});
    expect((await engine.extract(session))['text'], 'Still alive');
  });

  test('unresponsive health probe still retires the renderer', () async {
    final bridge = AndroidBrowserActionChannel(
      'dead-probe',
      deadline: const Duration(milliseconds: 10),
      probeDeadline: const Duration(milliseconds: 10),
    );
    await bridge.bind('view', 'script', 'key');
    reply = Completer<Object?>();
    probeReply = Completer<bool>();
    await expectLater(
      bridge.call('snapshot', {}),
      throwsA(isA<TimeoutException>()),
    );
    expect(calls.where((c) => c.method == 'close'), hasLength(1));
    await expectLater(
      bridge.call('snapshot', {}),
      throwsA(isA<BrowserSessionException>()),
    );
    reply!.complete({'doc': 'late'});
    probeReply!.complete(true);
    await bridge.close();
  });

  test(
    'native read deadline is unknown and preserves a healthy session',
    () async {
      final bridge = AndroidBrowserActionChannel('native-read-timeout');
      await bridge.bind('view', 'script', 'key');
      nativeFailure = PlatformException(code: 'browser_native_action_timeout');
      await expectLater(
        bridge.call('extract', {}),
        throwsA(
          isA<BrowserSessionException>().having(
            (e) => e.status,
            'unknown',
            BrowserNavigationStatus.timedOut,
          ),
        ),
      );
      expect(calls.where((c) => c.method == 'close'), isEmpty);
      nativeFailure = null;
      expect(await bridge.call('extract', {}), {'code': 'OK'});
      await bridge.close();
    },
  );

  test(
    'snapshot document replacement is fast and retryable without retirement',
    () async {
      final bridge = AndroidBrowserActionChannel('replaced-snapshot');
      await bridge.bind('view', 'script', 'key');
      reply = Completer<Object?>();
      final read = bridge.call('snapshot', {});
      final checked = expectLater(
        read,
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'retryable',
            'browser_native_document_changed',
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      reply!.completeError(
        PlatformException(code: 'browser_native_document_changed'),
      );
      await checked;
      expect(calls.where((c) => c.method == 'close'), isEmpty);
      reply = Completer<Object?>()..complete({'doc': 'new'});
      expect(await bridge.call('snapshot', {}), {'doc': 'new'});
      await bridge.close();
    },
  );

  test('native document readiness does not run a snapshot', () {
    final source = File(
      'android/app/src/main/kotlin/com/marko/unboundchat/browser/AndroidBrowserActionChannel.kt',
    ).readAsStringSync();
    final ready = source.split('val ready = ').last.split('\n').first;
    expect(ready, contains('documentIdentity()'));
    expect(ready, contains('url:location.href'));
    expect(ready, isNot(contains('.snapshot(')));
  });

  for (final method in ['extract', 'waitFor']) {
    test('$method retries one document change after readiness', () async {
      final bridge = AndroidBrowserActionChannel('retry-$method');
      await bridge.bind('view', 'script', 'key');
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(id: bridge.sessionId, runId: 1);
      engine.attachController(session, _Controller(), androidBridge: bridge);
      addTearDown(engine.dispose);
      failures.addAll([
        'browser_native_document_changed',
        'browser_native_document_not_ready',
      ]);
      reply = Completer<Object?>()..complete({'code': 'OK', 'text': 'Arrived'});
      final value = method == 'extract'
          ? await engine.extract(session)
          : await engine.waitFor(session, urlContains: 'next');
      expect(value['code'], 'OK');
      expect(calls.where((c) => c.method == 'call'), hasLength(3));
      failures.addAll([
        'browser_native_document_changed',
        'browser_native_document_changed',
      ]);
      await expectLater(
        engine.extract(session),
        throwsA(isA<PlatformException>()),
      );
      expect(calls.where((c) => c.method == 'call'), hasLength(5));
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testWidgets('$platform refuses pending-dialog reads and actions', (
      tester,
    ) async {
      final bridge = AndroidBrowserActionChannel('pending-dialog');
      await bridge.bind('view', 'script', 'key');
      final controller = _Controller();
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: platform,
      );
      final session = BrowserSession.create(
        id: bridge.sessionId,
        runId: 1,
        currentUrl: Uri.parse('https://example.com/'),
      );
      engine.attachController(session, controller, androidBridge: bridge);
      addTearDown(engine.dispose);
      final dialog = engine.nativeConfirmRequested(session.id, 'Continue?');
      final refused = throwsA(
        isA<BrowserSessionException>()
            .having((error) => error.errorType, 'type', 'dialog_pending')
            .having(
              (error) => error.status,
              'status',
              BrowserNavigationStatus.blocked,
            ),
      );
      await expectLater(engine.snapshot(session), refused);
      await expectLater(
        engine.act(
          session,
          BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
        ),
        refused,
      );
      await tester.pump(const Duration(seconds: 26));
      expect((await engine.pendingDialog(session))['pending'], true);
      expect(
        calls.where((c) => c.method == 'call' || c.method == 'close'),
        isEmpty,
      );
      expect(await engine.answerDialog(session, accept: true), true);
      expect(await dialog, true);
      await tester.pump();
      expect(calls.where((c) => c.method == 'call'), isEmpty);
      verifyNever(
        () => controller.evaluateJavascript(
          source: any(named: 'source'),
          contentWorld: any(named: 'contentWorld'),
        ),
      );
      if (platform == TargetPlatform.android) {
        reply = Completer<Object?>()
          ..complete({
            'code': 'OK',
            'beforeRev': 1,
            'afterRev': 2,
            'url': 'https://example.com/',
            'navigated': false,
            'changedRefs': <String>[],
          });
        expect(
          (await engine.act(
            session,
            BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
          )).ok,
          true,
        );
        expect(calls.where((c) => c.method == 'call'), hasLength(1));
      }
    });
  }

  test(
    'alert on load refuses the first read without closing the session',
    () async {
      final view = _Headless(), controller = _Controller();
      when(() => view.id).thenReturn('alert-view');
      when(() => view.webViewController).thenReturn(controller);
      when(() => view.run()).thenAnswer((_) async {});
      when(() => view.dispose()).thenAnswer((_) async {});
      when(
        () => controller.getUrl(),
      ).thenAnswer((_) async => WebUri('https://example.com/'));
      when(() => controller.canGoBack()).thenAnswer((_) async => false);
      when(() => controller.canGoForward()).thenAnswer((_) async => false);
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        headlessViewFactory: () => view,
        persistentSignIn: () async => true,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      addTearDown(engine.dispose);
      late Future<void> dialog;
      when(
        () => controller.loadUrl(urlRequest: any(named: 'urlRequest')),
      ).thenAnswer((_) async {
        dialog = engine.nativeAlertRequested('alert-on-load', 'Hello');
        engine.nativeNavigationCompleted('alert-on-load');
      });
      final opened = await engine.openUrl(
        sessionId: 'alert-on-load',
        runId: 1,
        url: Uri.parse('https://example.com/'),
      );
      expect(opened.isSuccess, true);
      final session = opened.session!;
      await expectLater(
        engine.snapshot(session),
        throwsA(
          isA<BrowserSessionException>().having(
            (error) => error.errorType,
            'type',
            'dialog_pending',
          ),
        ),
      );
      expect((await engine.pendingDialog(session))['type'], 'alert');
      expect(
        calls.where((c) => c.method == 'call' || c.method == 'close'),
        isEmpty,
      );
      expect(await engine.answerDialog(session, accept: false), true);
      await dialog;
      reply = Completer<Object?>()..complete({'text': 'After alert'});
      expect((await engine.extract(session))['text'], 'After alert');
    },
  );

  testWidgets('dialog held past 18 seconds keeps the action and reads usable', (
    tester,
  ) async {
    final bridge = AndroidBrowserActionChannel('held-dialog');
    await bridge.bind('view', 'script', 'key');
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
    );
    final session = BrowserSession.create(
      id: bridge.sessionId,
      runId: 1,
      currentUrl: Uri.parse('https://example.com/'),
    );
    engine.attachController(session, _Controller(), androidBridge: bridge);
    addTearDown(engine.dispose);
    reply = Completer<Object?>();
    final action = engine.act(
      session,
      BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
    );
    await tester.pump();
    final dialog = engine.nativeConfirmRequested(session.id, 'Continue?');
    expect((await action).code, BrowserActionCode.needsUser);
    await tester.pump(const Duration(seconds: 19));
    expect((await engine.pendingDialog(session))['pending'], true);
    expect(calls.where((c) => c.method == 'close'), isEmpty);
    expect(await engine.answerDialog(session, accept: true), true);
    expect(await dialog, true);
    reply!.complete({
      'code': 'OK',
      'beforeRev': 1,
      'afterRev': 2,
      'url': 'https://example.com/',
      'navigated': false,
      'changedRefs': <String>[],
    });
    await tester.pump();
    reply = Completer<Object?>()..complete({'text': 'After dialog'});
    expect((await engine.extract(session))['text'], 'After dialog');
  });

  test('Android returns the awaited action result once', () async {
    final bridge = AndroidBrowserActionChannel('session');
    await bridge.bind('view', 'script', 'key');
    reply = Completer<Object?>();
    final action = bridge.call('act', {'doc': 'document', 'ref': 'e1'});
    await Future<void>.delayed(Duration.zero);
    reply!.complete({'code': 'OK', 'afterRev': 2});
    expect(await action, {'code': 'OK', 'afterRev': 2});
    expect(calls.where((call) => call.method == 'call'), hasLength(1));
    await bridge.close();
  });

  test('a reply that is not one JSON text is a typed bridge failure', () async {
    // Native used to send a bare string result unquoted; jsonDecode then threw
    // an untyped FormatException out of the action channel.
    final bridge = AndroidBrowserActionChannel('session');
    await bridge.bind('view', 'script', 'key');
    rawReply = 'Ready';
    await expectLater(
      bridge.call('extract', {}),
      throwsA(
        isA<BrowserSessionException>()
            .having(
              (e) => e.errorType,
              'error type',
              'browser_native_reply_invalid',
            )
            .having(
              (e) => e.errorCode,
              'error code',
              'agent_browser_page_bridge_unavailable',
            ),
      ),
    );
    rawReply = null;
    expect(await bridge.call('extract', {}), {'code': 'OK'});
    expect(calls.where((call) => call.method == 'close'), isEmpty);
    await bridge.close();
  });

  test('an unusable action reply leaves the session open', () async {
    final bridge = AndroidBrowserActionChannel('unusable-reply');
    await bridge.bind('view', 'script', 'key');
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
    );
    final session = BrowserSession.create(
      id: bridge.sessionId,
      runId: 1,
      currentUrl: Uri.parse('https://example.com/'),
    );
    engine.attachController(session, _Controller(), androidBridge: bridge);
    addTearDown(engine.dispose);
    rawReply = 'clicked';
    final outcome = await engine.act(
      session,
      BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
    );
    expect(outcome.code, BrowserActionCode.timeout, reason: 'effect unknown');
    expect(calls.where((call) => call.method == 'close'), isEmpty);
    expect(engine.nativeSessionIds, contains(session.id));
  });

  test('unsupported provider is read-only with a typed error', () async {
    supported = false;
    final bridge = AndroidBrowserActionChannel('session');
    await bridge.bind('view', 'script', 'key');
    expect(bridge.actionsAvailable, isFalse);
    await expectLater(
      bridge.call('act', {}),
      throwsA(
        isA<BrowserSessionException>().having(
          (error) => error.errorType,
          'error type',
          'browser_actions_require_webview_update',
        ),
      ),
    );
    expect(calls.where((call) => call.method == 'call'), isEmpty);
    await bridge.close();
  });

  test('Stop settles the owner and ignores a late reply', () async {
    final bridge = AndroidBrowserActionChannel('session');
    await bridge.bind('view', 'script', 'key');
    reply = Completer<Object?>();
    final action = bridge.call('act', {});
    final expectation = expectLater(
      action,
      throwsA(isA<BrowserSessionException>()),
    );
    await Future<void>.delayed(Duration.zero);
    await bridge.close();
    await expectation;
    reply!.complete({'code': 'OK'});
    await Future<void>.delayed(Duration.zero);
    expect(calls.where((call) => call.method == 'call'), hasLength(1));
    await expectLater(
      bridge.call('act', {}),
      throwsA(isA<BrowserSessionException>()),
    );
  });

  test('action timeout keeps the channel usable and never retries', () async {
    final bridge = AndroidBrowserActionChannel(
      'session',
      deadline: const Duration(milliseconds: 10),
    );
    await bridge.bind('view', 'script', 'key');
    reply = Completer<Object?>();
    await expectLater(bridge.call('act', {}), throwsA(isA<TimeoutException>()));
    expect(calls.where((call) => call.method == 'close'), isEmpty);
    expect(calls.where((call) => call.method == 'call'), hasLength(1));
    reply!.complete({'code': 'OK'});
    reply = null;
    expect(await bridge.call('extract', {}), {'code': 'OK'});
    await bridge.close();
  });
  for (final retire in ['stop']) {
    test('engine joins $retire before releasing the Android lease', () async {
      final bridge = AndroidBrowserActionChannel(
        'owned-$retire',
        deadline: const Duration(milliseconds: 15),
      );
      await bridge.bind('view', 'script', 'key');
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(
        id: bridge.sessionId,
        runId: 1,
        currentUrl: Uri.parse('https://example.com/'),
      );
      engine.attachController(session, _Controller(), androidBridge: bridge);
      addTearDown(engine.dispose);
      reply = Completer<Object?>();
      final action = engine.act(
        session,
        BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
      );
      await Future<void>.delayed(Duration.zero);
      if (retire == 'stop') await engine.closeSession(session.id);
      expect((await action).code, BrowserActionCode.timeout);
      final next = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      addTearDown(next.dispose);
      next.attachController(
        BrowserSession.create(id: 'next-$retire', runId: 2),
        _Controller(),
      );
      reply!.complete({'code': 'OK'});
      await Future<void>.delayed(Duration.zero);
      expect(calls.where((call) => call.method == 'call'), hasLength(1));
    });
  }

  test('engine reads while an old provider refuses page actions', () async {
    supported = false;
    final bridge = AndroidBrowserActionChannel('old-provider');
    await bridge.bind('view', 'script', 'key');
    final controller = _Controller();
    when(
      () => controller.evaluateJavascript(
        source: any(named: 'source'),
        contentWorld: any(named: 'contentWorld'),
      ),
    ).thenAnswer(
      (_) async => {
        'text': 'Still readable',
        'url': 'https://example.com/',
        'truncated': false,
      },
    );
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
    );
    final session = BrowserSession.create(
      id: bridge.sessionId,
      runId: 1,
      currentUrl: Uri.parse('https://example.com/'),
    );
    engine.attachController(session, controller, androidBridge: bridge);
    addTearDown(engine.dispose);
    expect((await engine.extract(session))['text'], 'Still readable');
    await expectLater(
      engine.act(
        session,
        BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
      ),
      throwsA(
        isA<BrowserSessionException>().having(
          (e) => e.errorCode,
          'typed error',
          'browser_actions_require_webview_update',
        ),
      ),
    );
    expect(calls.where((call) => call.method == 'call'), isEmpty);
  });

  test(
    'engine returns the real async result and keeps approval bytes',
    () async {
      final bridge = AndroidBrowserActionChannel('real-result');
      await bridge.bind('view', 'script', 'key');
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(
        id: bridge.sessionId,
        runId: 1,
        currentUrl: Uri.parse('https://example.com/'),
      );
      engine.attachController(session, _Controller(), androidBridge: bridge);
      addTearDown(engine.dispose);
      reply = Completer<Object?>();
      final request = BrowserActionRequest(
        doc: 'a' * 32,
        ref: 'e1',
        action: 'click',
        expectName: 'Approved',
        expectRole: 'button',
        approvedSubmit: const {
          'url': 'https://example.com/',
          'digest': 'retained',
          'method': 'post',
          'enctype': 'application/x-www-form-urlencoded',
        },
      );
      final action = engine.act(session, request);
      await Future<void>.delayed(Duration.zero);
      reply!.complete({
        'code': 'OK',
        'beforeRev': 1,
        'afterRev': 2,
        'url': 'https://example.com/',
        'navigated': false,
        'changedRefs': <String>[],
      });
      final outcome = await action;
      expect(outcome.code, BrowserActionCode.ok);
      expect(outcome.afterRev, 2);
      final dispatches = calls.where((call) => call.method == 'call').toList();
      expect(dispatches, hasLength(1));
      expect((dispatches.single.arguments as Map)['args'], request.toJson());
    },
  );

  for (final changed in ['document', 'target', 'approval']) {
    test(
      'engine preserves native refusal for changed $changed without replay',
      () async {
        final bridge = AndroidBrowserActionChannel('changed-$changed');
        await bridge.bind('view', 'script', 'key');
        final engine = InAppWebViewBrowserSessionEngine.testing(
          platform: TargetPlatform.android,
        );
        final session = BrowserSession.create(
          id: bridge.sessionId,
          runId: 1,
          currentUrl: Uri.parse('https://example.com/'),
        );
        engine.attachController(session, _Controller(), androidBridge: bridge);
        addTearDown(engine.dispose);
        validateIdentity = true;
        final good = BrowserActionRequest(
          doc: 'a' * 32,
          ref: 'e1',
          action: 'click',
          approvedSubmit: const {'digest': 'retained'},
        );
        expect((await engine.act(session, good)).code, BrowserActionCode.ok);
        final outcome = await engine.act(
          session,
          BrowserActionRequest(
            doc: changed == 'document' ? 'b' * 32 : 'a' * 32,
            ref: changed == 'target' ? 'e2' : 'e1',
            action: 'click',
            approvedSubmit: changed == 'approval'
                ? const {'digest': 'changed'}
                : const {'digest': 'retained'},
          ),
        );
        expect(outcome.code, BrowserActionCode.staleRef);
        expect((await engine.act(session, good)).code, BrowserActionCode.ok);
        expect(calls.where((call) => call.method == 'call'), hasLength(3));
      },
    );
  }
  for (final action in ['click', 'press', 'fill']) {
    test('engine preserves observed navigation receipt for $action', () async {
      final bridge = AndroidBrowserActionChannel('observed-$action');
      await bridge.bind('view', 'script', 'key');
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(
        id: bridge.sessionId,
        runId: 1,
        currentUrl: Uri.parse('https://example.com/source'),
      );
      engine.attachController(session, _Controller(), androidBridge: bridge);
      addTearDown(engine.dispose);
      rawReply = jsonEncode({
        'code': 'OK',
        'beforeRev': 1,
        'afterRev': 0,
        'url':
            'https://other.example/arrived?PRIVATE_QUERY=sentinel#PRIVATE_FRAGMENT',
        'doc': 'b' * 32,
        'navigated': true,
        'changedRefs': <String>[],
      });
      final outcome = await engine.act(
        session,
        BrowserActionRequest(
          doc: 'a' * 32,
          ref: 'e1',
          action: action,
          key: action == 'press' ? 'Enter' : null,
          text: action == 'fill' ? 'query' : null,
        ),
      );
      expect(outcome.code, BrowserActionCode.ok);
      expect(outcome.navigated, true);
      expect(outcome.toToolJson()['url'], 'https://other.example/arrived');
      expect(calls.where((call) => call.method == 'call'), hasLength(1));
      expect(calls.where((call) => call.method == 'close'), isEmpty);
      // The replacement world's native cache rejects an old document/ref.
      rawReply = jsonEncode({
        'code': 'STALE_REF',
        'beforeRev': 0,
        'afterRev': 0,
        'url': 'https://other.example/arrived',
        'navigated': false,
        'changedRefs': <String>[],
      });
      expect(
        (await engine.act(
          session,
          BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: action),
        )).code,
        BrowserActionCode.staleRef,
      );
    });
  }
  test(
    'navigation settles an uncertain action and keeps the new page readable',
    () async {
      final bridge = AndroidBrowserActionChannel('new-document');
      await bridge.bind('view', 'script', 'key');
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(
        id: bridge.sessionId,
        runId: 1,
        currentUrl: Uri.parse('https://example.com/'),
      );
      engine.attachController(session, _Controller(), androidBridge: bridge);
      addTearDown(engine.dispose);
      nativeFailure = PlatformException(
        code: 'browser_native_document_changed',
      );
      final outcome = await engine.act(
        session,
        BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
      );
      expect(outcome.code, BrowserActionCode.timeout);
      expect(calls.where((call) => call.method == 'close'), isEmpty);
      nativeFailure = null;
      reply = Completer<Object?>()..complete({'text': 'New page'});
      expect((await engine.extract(session))['text'], 'New page');
      expect(calls.where((call) => call.method == 'call'), hasLength(2));
    },
  );
  test(
    'failed native retirement can be joined again without replaying an action',
    () async {
      final bridge = AndroidBrowserActionChannel('cleanup-retry');
      await bridge.bind('view', 'script', 'key');
      rejectClose = true;
      await expectLater(bridge.close(), throwsA(isA<PlatformException>()));
      rejectClose = false;
      await bridge.close();
      await expectLater(
        bridge.call('act', {}),
        throwsA(isA<BrowserSessionException>()),
      );
      expect(calls.where((call) => call.method == 'close'), hasLength(2));
      expect(calls.where((call) => call.method == 'call'), isEmpty);
    },
  );
}
