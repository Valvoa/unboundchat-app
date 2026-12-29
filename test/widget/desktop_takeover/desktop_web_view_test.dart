// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_profile_gate.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import '../../helpers/recording_browser_profile_engine.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/desktop_takeover/domain/desktop_viewer.dart';
import 'package:unboundchat/features/desktop_takeover/presentation/desktop_web_view.dart';

import 'viewer_fixture.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

class FixtureBundle extends CachingAssetBundle {
  @override
  Future<String> loadString(String key, {bool cache = true}) =>
      SynchronousFuture(File(key).readAsStringSync());
  @override
  Future<ByteData> load(String key) =>
      SynchronousFuture(ByteData.sublistView(File(key).readAsBytesSync()));
}

class FailingBundle extends FixtureBundle {
  @override
  Future<String> loadString(String key, {bool cache = true}) =>
      Future.error(StateError('private-asset-detail'));
}

class Controller extends PlatformInAppWebViewController {
  Controller()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'desktop-test'),
      );
  final handlers = <String, JavaScriptHandlerCallback>{};
  final scripts = <String>[];
  WebUri url = WebUri('https://desktop.invalid/');
  Completer<WebUri?>? pendingUrl;
  @override
  Future<WebUri?> getUrl() async =>
      pendingUrl == null ? url : await pendingUrl!.future;
  @override
  void addJavaScriptHandler({
    required String handlerName,
    required JavaScriptHandlerCallback callback,
  }) {
    handlers[handlerName] = callback;
  }

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    scripts.add(source);
    return true;
  }
}

class NativeWidget extends PlatformInAppWebViewWidget {
  NativeWidget(super.params, this.controller) : super.implementation();
  final Controller controller;
  bool created = false;
  @override
  Widget build(BuildContext context) {
    if (!created) {
      created = true;
      params.onWebViewCreated?.call(
        InAppWebViewController.fromPlatform(platform: controller),
      );
    }
    return const SizedBox.expand();
  }

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      InAppWebViewController.fromPlatform(platform: controller) as T;
  @override
  void dispose() {}
}

class NativePlatform extends InAppWebViewPlatform {
  final controller = Controller();
  PlatformInAppWebViewWidgetCreationParams? params;
  bool? loggingAtCreation;
  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) {
    this.params = params;
    loggingAtCreation =
        PlatformInAppWebViewController.debugLoggingSettings.enabled;
    return NativeWidget(params, controller);
  }
}

class BridgeViewer extends Viewer {
  final sent = <List<int>>[];
  int failures = 0;
  @override
  Future<void> send(Uint8List bytes) async {
    sent.add(List.of(bytes));
  }

  @override
  void renderFailed(Object error) {
    failures++;
    super.renderFailed(error);
  }
}

void main() {
  late NativePlatform native;
  late BridgeViewer viewer;
  late GlobalKey<DesktopWebViewState> key;
  late bool pluginLogging;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    pluginLogging = PlatformInAppWebViewController.debugLoggingSettings.enabled;
    PlatformInAppWebViewController.debugLoggingSettings.enabled = true;
    key = GlobalKey<DesktopWebViewState>();
    native = NativePlatform();
    InAppWebViewPlatform.instance = native;
    viewer = BridgeViewer();
    viewer.set(DesktopViewerState.watch);
  });
  tearDown(() {
    PlatformInAppWebViewController.debugLoggingSettings.enabled = pluginLogging;
  });
  Future<void> mount(WidgetTester tester, {bool control = false}) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: DesktopWebView(
            key: key,
            assetBundle: FixtureBundle(),
            viewer: viewer,
            control: control,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(native.params, isNotNull);
  }

  for (final platform in [TargetPlatform.linux, TargetPlatform.fuchsia]) {
    testWidgets('$platform never constructs the native WebView', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      debugDefaultTargetPlatformOverride = platform;
      try {
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: DesktopWebView(
                viewer: viewer,
                control: false,
                assetBundle: FixtureBundle(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(InAppWebView), findsNothing);
        expect(native.params, isNull);
        expect(logs.join(), contains('errorCode=desktop_admission_blocked'));
        expect(logs.join(), isNot(contains('operation=render_bundle')));
        await tester.pumpWidget(const SizedBox());
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets(
    'pending profile erasure refuses the desktop WebView before native creation',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        AgentBrowserProfileGate.pendingKey: 'pending-departure',
      });
      final engine = RecordingBrowserProfileEngine()
        ..erasureError = const BrowserSessionException(
          status: BrowserNavigationStatus.failed,
          errorType: 'browser_engine_unavailable',
        );
      final gate = AgentBrowserProfileGate(erase: engine.forgetAllData);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [agentBrowserProfileGateProvider.overrideWithValue(gate)],
          child: MaterialApp(
            home: DesktopWebView(
              viewer: viewer,
              control: false,
              assetBundle: FixtureBundle(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(native.params, isNull);
      expect(engine.opens, 0);
      expect(engine.erasures, 1);
      expect(
        (await SharedPreferences.getInstance()).containsKey(
          AgentBrowserProfileGate.pendingKey,
        ),
        isTrue,
      );
      expect(
        logs.any(
          (line) =>
              line.contains('event=agent.browser_native_call.failed') &&
              line.contains('errorCode=agent_browser_engine_unavailable'),
        ),
        isTrue,
      );
      expect(logs.join(), isNot(contains('pending-departure')));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('asset failure logs its cause before retiring the viewer', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: DesktopWebView(
            key: key,
            assetBundle: FailingBundle(),
            viewer: viewer,
            control: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(native.params, isNull);
    expect(viewer.failures, 1);
    expect(logs.join(), contains('event=agent.desktop_operation.failed'));
    expect(logs.join(), contains('operation=render_bundle'));
    expect(logs.join(), contains('errorCode=desktop_operation_failed'));
    expect(logs.join(), contains('errorType=StateError'));
    expect(logs.join(), isNot(contains('private-asset-detail')));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'only bundled document; private settings; exactly two bridge handlers',
    (tester) async {
      await mount(tester);
      expect(
        PlatformInAppWebViewController.debugLoggingSettings.enabled,
        false,
      );
      final p = native.params!, settings = p.initialSettings!;
      expect(p.initialUrlRequest, isNull);
      expect(p.initialData!.data, contains("connect-src 'none'"));
      expect(p.initialData!.baseUrl.toString(), 'https://desktop.invalid/');
      expect(
        settings.incognito,
        defaultTargetPlatform != TargetPlatform.android,
      );
      expect(settings.cacheEnabled, isFalse);
      expect(settings.saveFormData, isFalse);
      expect(settings.allowFileAccess, isFalse);
      expect(settings.allowContentAccess, isFalse);
      expect(settings.isInspectable, isFalse);
      expect(p.keepAlive, isNull);
      expect(
        native.controller.handlers.keys,
        unorderedEquals(['desktopStatus', 'desktopRfb']),
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
  for (final reason in [
    'bridge_argument_limit',
    'bridge_pending_limit',
    'bridge_invalid_call',
    'bridge_queue_unavailable',
  ]) {
    testWidgets('native $reason is in the exported log without content', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await mount(tester);
      native.params!.onConsoleMessage!(
        InAppWebViewController.fromPlatform(platform: native.controller),
        ConsoleMessage(message: 'private-password-keys'),
      );
      expect(logs.join(), isNot(contains('private-password-keys')));
      native.params!.onConsoleMessage!(
        InAppWebViewController.fromPlatform(platform: native.controller),
        ConsoleMessage(message: 'unbound_bridge_blocked:$reason'),
      );
      expect(viewer.failures, 1);
      expect(logs.join(), contains('agent.desktop_operation.failed'));
      expect(logs.join(), contains('reason=$reason'));
      expect(logs.join(), contains('errorCode=desktop_protocol_rejected'));
      expect(logs.join(), contains('errorType=StateError'));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }
  testWidgets('control keyboard uses local focus only and logs no characters', (
    tester,
  ) async {
    await mount(tester, control: true);
    await native.controller.handlers['desktopStatus']!(['ready']);
    await key.currentState!.showKeyboard();
    expect(
      native.controller.scripts,
      contains('window.desktopKeyboard("Keyboard")'),
    );
    expect(viewer.sent, isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
  testWidgets('bridge admits bounded RFB only after readiness', (tester) async {
    await mount(tester);
    await native.controller.handlers['desktopStatus']!(['ready']);
    expect(native.controller.scripts, contains('window.desktopStart(false)'));
    expect(
      await native.controller.handlers['desktopRfb']!([
        base64Encode([1, 2, 3]),
      ]),
      isTrue,
    );
    expect(viewer.sent, [
      [1, 2, 3],
    ]);
    expect(
      await native.controller.handlers['desktopRfb']!(['A' * 87385]),
      isFalse,
    );
    expect(viewer.failures, 1);
  });
  testWidgets('wrong origin and malformed bridge messages fail closed', (
    tester,
  ) async {
    await mount(tester);
    await native.controller.handlers['desktopStatus']!(['ready']);
    native.controller.url = WebUri('https://untrusted.invalid/');
    expect(await native.controller.handlers['desktopRfb']!(['AQ==']), isFalse);
    expect(viewer.sent, isEmpty);
    expect(viewer.failures, 1);
    expect(
      await native.controller.handlers['desktopRfb']!([
        {'key': 'private'},
      ]),
      isFalse,
    );
    expect(viewer.failures, 1);
  });
  testWidgets(
    'an old bridge reply cannot cross a mode change or poison the new view',
    (tester) async {
      await mount(tester);
      await native.controller.handlers['desktopStatus']!(['ready']);
      final pending = native.controller.pendingUrl = Completer<WebUri?>();
      final sending = native.controller.handlers['desktopRfb']!(['AQ==']);
      viewer.set(DesktopViewerState.control);
      pending.complete(WebUri('https://desktop.invalid/'));
      expect(await sending, isFalse);
      expect(viewer.sent, isEmpty);
      expect(viewer.failures, 0);
      expect(viewer.state, DesktopViewerState.control);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );
  testWidgets(
    'retirement clears the JS renderer; a failure status clears native UI',
    (tester) async {
      await mount(tester);
      await native.controller.handlers['desktopStatus']!(['failed']);
      expect(viewer.state, DesktopViewerState.failed);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(native.controller.scripts, contains('window.desktopClear?.()'));
    },
  );
}
