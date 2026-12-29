// SPDX-License-Identifier: MIT
// Device proof (1.5.158, N18): the agent browser live view survives its
// Activity being destroyed and recreated around the retained engine.
//
// Emulator only, in the separate diagnostic package. With Don't keep
// activities on, the host driver (integration_test/browser_live_reattach_host.sh)
// launches an APK built with this file as its entrypoint, waits until the live
// view shows a local fixture page, presses Home, relaunches, and checks the screen
// pixels of the live view. The test itself proves that the same session keeps
// its native callbacks: after the return, and after the live view unmounts.
//
// Logcat markers are key=value tokens only ("P158_LIVE ...").
import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:integration_test/integration_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/background/background_streaming_service.dart';
import 'package:unboundchat/services/logging/performance_monitor_service.dart';

import 'diagnostic_package_guard.dart';

const _pages = {
  // Solid colours the host can recognise in a raw screen capture.
  '/red': '#e0218a',
  '/green': '#00a86b',
  '/blue': '#1e5aff',
};
const _hostBudget = Duration(minutes: 3);
const _loadBudget = Duration(seconds: 15);

class _Sentry extends Mock implements SentryService {}

class _Performance extends Mock implements PerformanceMonitorService {}

void _marker(String fields) {
  // ignore: avoid_print
  print('P158_LIVE $fields');
}

String _page(String colour) =>
    '<!doctype html><html><head>'
    '<meta name="viewport" content="width=device-width,initial-scale=1">'
    '<style>html,body{margin:0;height:100%;background:$colour}</style>'
    '</head><body><h1 style="margin:0;padding:40px;color:#fff">p158</h1>'
    '</body></html>';

/// Names the dominant colour of a preview frame, or `none`.
String _colourOf(img.Image frame) {
  final pixel = frame.getPixel(frame.width ~/ 2, frame.height * 2 ~/ 3);
  final r = pixel.r.toInt(), g = pixel.g.toInt(), b = pixel.b.toInt();
  if (r > 170 && g < 110 && b > 80 && b < 200) return 'red';
  if (r < 80 && g > 120 && b > 60 && b < 160) return 'green';
  if (r < 100 && g < 140 && b > 200) return 'blue';
  return 'none';
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // A platform view only composes on real frames.
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  setUpAll(() async {
    await requireDiagnosticPackage();
    expect(Platform.isAndroid, isTrue);
    final device = await DeviceInfoPlugin().androidInfo;
    expect(
      device.isPhysicalDevice,
      isFalse,
      reason: 'The host driver destroys activities; emulator only.',
    );
  });

  testWidgets(
    'live view repaints after Activity recreation and keeps its callbacks',
    (tester) async {
      final clock = Stopwatch()..start();
      // Local fixtures: no network, and the page colour identifies the load.
      const origin = 'https://fixture.invalid';
      // As in production during an agent run: a held streaming lease keeps
      // the retained engine (and this isolate) alive without an Activity.
      final lifecycle = AppLifecycleService(
        sentry: _Sentry(),
        performanceMonitor: _Performance(),
        retainEngineOnActivityDetach: () => Platform.isAndroid,
      )..initialize();
      final streaming = BackgroundStreamingService(
        lifecycle: lifecycle,
        notificationPermissionResolver: () async => true,
      );
      await streaming.initialize();
      final lease = await streaming.acquireStreamingLease(
        key: 'p158:live_view_proof',
        notificationText: 'p158 live view proof',
      );

      var detachedAt = -1;
      final returned = Completer<void>();
      final states = AppLifecycleListener(
        onStateChange: (state) {
          final now = clock.elapsedMilliseconds;
          _marker('lifecycle=${state.name} atMs=$now');
          if (state == AppLifecycleState.detached && detachedAt < 0) {
            detachedAt = now;
          } else if (state == AppLifecycleState.resumed &&
              detachedAt >= 0 &&
              !returned.isCompleted) {
            returned.complete();
          }
        },
      );

      final loads = StreamController<String>.broadcast();
      final ready = Completer<InAppWebViewController>();
      final view = HeadlessInAppWebView(
        initialSize: browserViewport(TargetPlatform.android),
        initialSettings: browserWebViewSettings(
          TargetPlatform.android,
          persistent: false,
        ),
        onWebViewCreated: ready.complete,
        onLoadStop: (_, url) {
          final path = url?.path ?? '';
          _marker('load path=$path atMs=${clock.elapsedMilliseconds}');
          loads.add(path);
        },
      );
      // A second view that is never shown: its screenshot parent lives in the
      // Activity's tree, so the next host must take it back.
      final hiddenLoads = StreamController<String>.broadcast();
      final hiddenReady = Completer<InAppWebViewController>();
      final hidden = HeadlessInAppWebView(
        initialSize: browserViewport(TargetPlatform.android),
        initialSettings: browserWebViewSettings(
          TargetPlatform.android,
          persistent: false,
        ),
        onWebViewCreated: hiddenReady.complete,
        onLoadStop: (_, url) => hiddenLoads.add(url?.path ?? ''),
      );
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(
        id: 'p158-live-view',
        runId: 1,
        currentUrl: Uri.parse('$origin/red'),
      );
      addTearDown(() async {
        await engine.dispose();
        await view.dispose();
        await hidden.dispose();
        await hiddenLoads.close();
        states.dispose();
        await lease.release();
        await streaming.dispose();
        lifecycle.dispose();
        await loads.close();
      });

      await view.run();
      final controller = await ready.future.timeout(_loadBudget);
      engine.attachController(session, controller, ownedView: view);
      await hidden.run();
      final hiddenController = await hiddenReady.future.timeout(_loadBudget);

      /// Loads [path] into [target] and reports whether its load-stop callback
      /// reached Dart.
      Future<bool> loadInto(
        InAppWebViewController target,
        Stream<String> stops,
        String path,
      ) async {
        final stopped = stops.firstWhere((loaded) => loaded == path);
        await target.loadData(
          data: _page(_pages[path]!),
          baseUrl: WebUri('$origin$path'),
        );
        try {
          await stopped.timeout(_loadBudget);
          return true;
        } on TimeoutException {
          return false;
        }
      }

      Future<bool> load(String path) =>
          loadInto(controller, loads.stream, path);

      /// Names the colour a capture of the never-shown view sees right now.
      Future<String> hiddenCapture() async {
        final bytes = await hiddenController.takeScreenshot(
          screenshotConfiguration: ScreenshotConfiguration(
            snapshotWidth: liveThumbnailSnapshotWidth,
            compressFormat: CompressFormat.JPEG,
            quality: 60,
          ),
        );
        final frame = bytes == null ? null : img.decodeImage(bytes);
        return frame == null ? 'null' : _colourOf(frame);
      }

      /// Names the colour the session's preview capture sees right now.
      Future<String> preview() async {
        final bytes = await engine.captureLiveThumbnail(
          session.id,
          force: true,
        );
        final frame = bytes == null ? null : img.decodeImage(bytes);
        return frame == null ? 'null' : _colourOf(frame);
      }

      expect(await load('/red'), isTrue);
      expect(
        await loadInto(hiddenController, hiddenLoads.stream, '/green'),
        isTrue,
      );
      final hiddenBefore = await hiddenCapture();
      final showLive = ValueNotifier(true);
      addTearDown(showLive.dispose);
      final live = engine.buildLiveView(session.id);
      expect(live, isNotNull);
      await tester.pumpWidget(
        ColoredBox(
          color: Colors.black,
          child: ValueListenableBuilder<bool>(
            valueListenable: showLive,
            builder: (context, show, _) =>
                show ? SizedBox.expand(child: live) : const SizedBox.shrink(),
          ),
        ),
      );
      // Give the platform view time to compose its first frames.
      await Future<void>.delayed(const Duration(seconds: 3));
      _marker('phase=live_ready atMs=${clock.elapsedMilliseconds}');

      await returned.future.timeout(_hostBudget);
      final sessionKept = engine.nativeSessionIds.contains(session.id);
      _marker(
        'phase=returned atMs=${clock.elapsedMilliseconds} '
        'sessionKept=$sessionKept liveTab=${engine.activeLiveTabIdentity(session.id) != null}',
      );
      // The host captures the screen right after the return; hold still.
      await Future<void>.delayed(const Duration(seconds: 6));
      expect(
        await loadInto(hiddenController, hiddenLoads.stream, '/blue'),
        isTrue,
      );
      final hiddenAfter = await hiddenCapture();
      _marker('phase=hidden before=$hiddenBefore after=$hiddenAfter');

      final afterReturn = await load('/green');
      _marker('phase=green callbacks=${afterReturn ? 'ok' : 'timeout'}');
      await Future<void>.delayed(const Duration(seconds: 3));

      // The user closes the live view; the agent keeps browsing.
      showLive.value = false;
      await Future<void>.delayed(const Duration(seconds: 1));
      final afterUnmount = await load('/blue');
      final unmountedPreview = await preview();
      _marker(
        'phase=blue callbacks=${afterUnmount ? 'ok' : 'timeout'} '
        'preview=$unmountedPreview',
      );

      // Reopening shows the same session's current page.
      showLive.value = true;
      await Future<void>.delayed(const Duration(seconds: 3));
      _marker('phase=reopened atMs=${clock.elapsedMilliseconds}');
      await Future<void>.delayed(const Duration(seconds: 4));

      binding.reportData = {
        'session_kept': sessionKept,
        'callbacks_after_return': afterReturn,
        'callbacks_after_unmount': afterUnmount,
        'preview_after_unmount': unmountedPreview,
        'hidden_capture_before': hiddenBefore,
        'hidden_capture_after': hiddenAfter,
      };
      expect(sessionKept, isTrue);
      expect(hiddenBefore, 'green');
      expect(
        hiddenAfter,
        'blue',
        reason: 'a never-shown view is back in the new host for captures',
      );
      expect(afterReturn, isTrue, reason: 'load-stop after the new host');
      expect(
        afterUnmount,
        isTrue,
        reason: 'load-stop after the live view closed (navigation timeout)',
      );
      _marker('result=pass');
    },
    timeout: const Timeout(Duration(minutes: 6)),
  );
}
