// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

class _Headless extends Mock implements HeadlessInAppWebView {}

class _Controller extends Mock implements InAppWebViewController {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final lines = <String>[];
  setUpAll(() {
    registerFallbackValue(URLRequest(url: WebUri('https://example.com/')));
  });
  setUp(() {
    lines.clear();
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      lines.add(
        'event=$event ${data?.entries.map((e) => '${e.key}=${e.value}').join(' ')}',
      );
    });
  });
  tearDown(AppLogger.instance.clearBreadcrumbSink);

  Future<BrowserNavigationResult> open({
    required HeadlessInAppWebView Function() create,
    String url = 'https://example.com/',
  }) async {
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
      headlessViewFactory: create,
      hostLookup: (_) async => [InternetAddress('93.184.216.34')],
    );
    addTearDown(engine.dispose);
    return engine.openUrl(sessionId: 'probe', runId: 1, url: Uri.parse(url));
  }

  _Headless view() {
    final result = _Headless();
    when(() => result.run()).thenAnswer((_) async {});
    when(() => result.dispose()).thenAnswer((_) async {});
    when(() => result.id).thenReturn('exact-view');
    return result;
  }

  test(
    'headless creation errors keep a warning without private text',
    () async {
      expect(LogEvents.agentBrowserStartupDegraded.level, LogLevel.warning);
      final result = await open(
        create: () =>
            throw StateError('https://private.test/page?secret=value'),
      );
      expect(result.errorType, 'browser_engine_unavailable');
      expect(
        lines.join('\n'),
        contains('event=agent.browser_startup.degraded'),
      );
      expect(lines.join('\n'), contains('stage=headless_create'));
      expect(lines.join('\n'), contains('causeKind=state_error'));
      expect(lines.join('\n'), isNot(contains('private.test')));
    },
  );

  test('native run preserves the platform code, never its message', () async {
    final headless = view();
    when(() => headless.run()).thenThrow(
      PlatformException(
        code: 'native_startup_failed',
        message: 'https://private.test/page?secret=value',
        details: 'private page content',
      ),
    );
    final result = await open(create: () => headless);
    expect(result.errorType, 'browser_engine_unavailable');
    final log = lines.join('\n');
    expect(log, contains('stage=headless_run'));
    expect(log, contains('causeKind=platform_exception'));
    expect(log, contains('platformCode=native_startup_failed'));
    expect(log, isNot(contains('private')));
    verify(() => headless.dispose()).called(1);
  });

  test('missing controller has a source literal error code', () async {
    final headless = view();
    when(() => headless.webViewController).thenReturn(null);
    final result = await open(create: () => headless);
    expect(result.errorType, 'browser_engine_unavailable');
    expect(lines.join('\n'), contains('stage=controller_lookup'));
    expect(
      lines.join('\n'),
      contains('errorCode=agent_browser_controller_unavailable'),
    );
    verify(() => headless.dispose()).called(1);
  });

  test('URL policy failure is labelled before creating any view', () async {
    var created = false;
    final result = await open(
      create: () {
        created = true;
        return view();
      },
      url: 'http://127.0.0.1/',
    );
    expect(result.status, BrowserNavigationStatus.blocked);
    expect(created, isFalse);
    expect(lines.join('\n'), contains('stage=url_policy'));
  });

  test('service URL rejection is logged before native startup', () async {
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
      headlessViewFactory: () => throw StateError('must not create a view'),
    );
    final service = AgentBrowserSessionService(engine: engine);
    addTearDown(() async {
      await service.dispose();
      await engine.dispose();
    });
    final result = await service.openUrl(runId: 1, url: 'about:blank');
    expect(result.status, BrowserNavigationStatus.blocked);
    expect(result.errorType, 'unsupported_url_scheme');
    expect(lines.join('\n'), contains('stage=url_policy'));
    expect(lines.join('\n'), isNot(contains('headless_create')));
  });

  test('startup timeout has its own warning outcome', () async {
    final headless = view();
    when(() => headless.run()).thenThrow(TimeoutException('private detail'));
    final result = await open(create: () => headless);
    expect(result.status, BrowserNavigationStatus.timedOut);
    expect(result.errorType, 'timeout');
    final log = lines.join('\n');
    expect(log, contains('event=agent.browser_startup.timed_out'));
    expect(log, contains('stage=headless_run'));
    expect(log, contains('causeKind=timeout_exception'));
    expect(log, isNot(contains('event=agent.browser_startup.degraded')));
  });

  test('binding failure stays read-only and reports its real stage', () async {
    const channel = MethodChannel('unboundchat/android_browser_actions');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async {
          throw PlatformException(code: 'browser_native_boundary_unavailable');
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
    final headless = view(), controller = _Controller();
    when(() => headless.webViewController).thenReturn(controller);
    when(
      () => controller.loadUrl(urlRequest: any(named: 'urlRequest')),
    ).thenThrow(PlatformException(code: 'load_fixture_failed'));
    final result = await open(create: () => headless);
    // Reaching load proves failed binding did not kill read-only startup.
    expect(result.errorType, 'navigation_failed');
    final log = lines.join('\n');
    expect(log, contains('stage=isolated_world_bind'));
    expect(log, contains('platformCode=browser_native_boundary_unavailable'));
    expect(log, contains('stage=initial_load'));
    expect(log, contains('platformCode=load_fixture_failed'));
    verify(() => headless.dispose()).called(1);
  });
}
