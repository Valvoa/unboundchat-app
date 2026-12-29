// SPDX-License-Identifier: MIT
import 'dart:ui' show FrameTiming;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../helpers/silent_error_log_capture.dart';
import 'package:unboundchat/services/logging/performance_models.dart';
import 'package:unboundchat/services/logging/performance_monitor_service.dart';
import 'package:unboundchat/services/logging/performance_settings_provider.dart';

FrameTiming _frameTiming(int totalUs) => FrameTiming(
  vsyncStart: 0,
  buildStart: 0,
  buildFinish: totalUs,
  rasterStart: totalUs,
  rasterFinish: totalUs,
  rasterFinishWallTime: totalUs,
);

void reportFrame(WidgetTester tester, int totalUs) {
  tester.platformDispatcher.onReportTimings?.call([_frameTiming(totalUs)]);
}

class _DisplayTestBinding extends AutomatedTestWidgetsFlutterBinding {
  TestPlatformDispatcher? dispatcherOverride;

  @override
  TestPlatformDispatcher get platformDispatcher =>
      dispatcherOverride ?? super.platformDispatcher;
}

class _DisplayTestDispatcher extends Fake implements TestPlatformDispatcher {
  _DisplayTestDispatcher(this.testView, this.displays);

  final _DisplayTestView testView;

  @override
  final List<TestDisplay> displays;

  @override
  Iterable<TestFlutterView> get views => [testView];
}

class _DisplayTestView extends Fake implements TestFlutterView {
  TestDisplay? reportedDisplay;
  bool assertDisplayExists = false;
  int displayReads = 0;

  @override
  TestDisplay get display {
    displayReads++;
    if (assertDisplayExists) assert(reportedDisplay != null);
    return reportedDisplay!;
  }
}

void main() {
  final binding = _DisplayTestBinding();

  testWidgets('missing view display keeps frame monitoring and recovers', (
    tester,
  ) async {
    final capture = SilentErrorLogCapture()..install();
    addTearDown(capture.clear);
    tester.view.display.refreshRate = 120;
    addTearDown(tester.view.display.resetRefreshRate);
    final monitor = PerformanceMonitorService(
      loadConfig: () async => const PerformanceConfig(logSummaries: false),
    );
    addTearDown(monitor.dispose);
    await monitor.initialize();
    expect(monitor.config.targetFrameTimeMs, closeTo(1000 / 120, .001));

    final onReportTimings = tester.platformDispatcher.onReportTimings!;
    final fallback = TestDisplay(tester.platformDispatcher, tester.view.display)
      ..refreshRate = 60;
    final view = _DisplayTestView();
    final dispatcher = _DisplayTestDispatcher(view, [fallback]);

    void frame() {
      binding.dispatcherOverride = dispatcher;
      try {
        expect(() => onReportTimings([_frameTiming(10000)]), returnsNormally);
      } finally {
        binding.dispatcherOverride = null;
      }
      expect(tester.takeException(), isNull);
    }

    frame();
    view.assertDisplayExists = true;
    frame();
    expect(monitor.config.targetFrameTimeMs, closeTo(1000 / 60, .001));
    expect(monitor.getSessionStats().jankCount, 0);

    view.reportedDisplay = tester.view.display;
    frame();
    expect(monitor.config.targetFrameTimeMs, closeTo(1000 / 120, .001));
    expect(monitor.getSessionStats().jankCount, 1);

    view.reportedDisplay = null;
    dispatcher.displays.clear();
    frame();
    expect(monitor.config.targetFrameTimeMs, closeTo(1000 / 120, .001));
    expect(monitor.getSessionStats().totalFrames, 4);
    expect(view.displayReads, 4);
    expect(
      capture.lines.where(
        (line) => line.contains('state=view_display_missing'),
      ),
      [contains('event=performance.monitoring.observed')],
    );
  });

  testWidgets('restart restores opt-out without mounting settings', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'perf_enabled': false,
      'perf_severe_jank_threshold': 80.0,
      'perf_log_summaries': false,
      'perf_log_severe_jank': false,
    });
    final capture = SilentErrorLogCapture()..install();
    addTearDown(capture.clear);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final monitor = container.read(performanceMonitorServiceProvider);
    await tester.runAsync(monitor.initialize);
    expect(monitor.isMonitoring, isFalse);
    expect(monitor.config.severeJankThresholdMs, 80);
    expect(monitor.config.logSummaries, isFalse);
    expect(monitor.config.logSevereJankImmediately, isFalse);
    reportFrame(tester, 100000);
    await tester.pump(const Duration(minutes: 5));
    expect(monitor.getSessionStats().totalFrames, 0);
    expect(capture.lines.join(), contains('enabled=false'));

    final settings = container.read(performanceSettingsProvider.notifier);
    await tester.runAsync(() => settings.setEnabled(true));
    expect(monitor.isMonitoring, isTrue);
    reportFrame(tester, 100000);
    expect(monitor.getSessionStats().totalFrames, 1);
    await tester.runAsync(() => settings.setEnabled(false));
    expect(monitor.isMonitoring, isFalse);
    reportFrame(tester, 100000);
    expect(monitor.getSessionStats().totalFrames, 1);
  });

  testWidgets('restart restores thresholds before the first frame', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'perf_severe_jank_threshold': 80.0,
      'perf_log_summaries': false,
    });
    tester.view.display.refreshRate = 120;
    addTearDown(tester.view.display.resetRefreshRate);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final monitor = container.read(performanceMonitorServiceProvider);
    await tester.runAsync(monitor.initialize);
    reportFrame(tester, 60000);
    expect(monitor.getSessionStats().severeJankCount, 0);
    expect(monitor.config.targetFrameTimeMs, closeTo(1000 / 120, .001));
    await tester.runAsync(
      () => container
          .read(performanceSettingsProvider.notifier)
          .setSevereJankThreshold(30),
    );
    reportFrame(tester, 40000);
    expect(monitor.getSessionStats().severeJankCount, 1);
  });

  testWidgets('session distribution survives rolling-buffer eviction', (
    tester,
  ) async {
    final monitor = PerformanceMonitorService();
    addTearDown(monitor.dispose);
    await monitor.initialize();
    monitor.updateConfig(const PerformanceConfig(logSummaries: false));
    for (var i = 0; i < 1001; i++) {
      reportFrame(tester, 40000);
    }
    for (var i = 0; i < 1000; i++) {
      reportFrame(tester, 10000);
    }
    expect(monitor.calculateStats().avgFrameTimeMs, 10);
    final session = monitor.getSessionStats();
    expect(session.totalFrames, 2001);
    expect(session.avgFrameTimeMs, closeTo(50040 / 2001, .0001));
    expect(session.p95FrameTimeMs, 40);
    expect(session.p99FrameTimeMs, 40);
    expect(session.jankCount, 1001);
  });

  testWidgets('session statistics and exported average survive summary ticks', (
    tester,
  ) async {
    final capture = SilentErrorLogCapture()..install();
    addTearDown(capture.clear);
    final monitor = PerformanceMonitorService();
    addTearDown(monitor.dispose);
    await monitor.initialize();
    reportFrame(tester, 20000);
    reportFrame(tester, 40000);
    await tester.pump(const Duration(minutes: 5));
    expect(monitor.calculateStats().totalFrames, 0);
    final session = monitor.getSessionStats();
    expect(session.totalFrames, 2);
    expect(session.avgFrameTimeMs, 30);
    expect(session.p95FrameTimeMs, 40);
    expect(session.p99FrameTimeMs, 40);
    monitor.logSessionSummary();
    expect(capture.lines.last, contains('avgMs=30'));
    reportFrame(tester, 9000);
    expect(monitor.getSessionStats().avgFrameTimeMs, 23);
    expect(monitor.getSessionStats().p95FrameTimeMs, 40);
    monitor.dispose();
  });

  testWidgets(
    'disposing during preference restoration cannot start monitoring',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer();
      final monitor = container.read(performanceMonitorServiceProvider);
      final initialization = monitor.initialize();
      container.dispose();
      await tester.runAsync(() => initialization);
      expect(monitor.isMonitoring, isFalse);
      reportFrame(tester, 100000);
      expect(monitor.getSessionStats().totalFrames, 0);
    },
  );

  testWidgets('settings cannot reset the active 120 Hz budget to 60 Hz', (
    tester,
  ) async {
    tester.view.display.refreshRate = 120;
    addTearDown(tester.view.display.resetRefreshRate);
    final monitor = PerformanceMonitorService();
    addTearDown(monitor.dispose);
    await monitor.initialize();
    monitor.updateConfig(const PerformanceSettings().toConfig());
    expect(monitor.config.targetFrameTimeMs, closeTo(1000 / 120, .001));
    expect(monitor.config.jankThresholdMs, closeTo(1000 / 120, .001));
    monitor.dispose();
  });

  testWidgets('each frame uses its display budget, including a rate change', (
    tester,
  ) async {
    tester.view.display.refreshRate = 120;
    addTearDown(tester.view.display.resetRefreshRate);
    final monitor = PerformanceMonitorService();
    addTearDown(monitor.dispose);
    await monitor.initialize();
    monitor.updateConfig(const PerformanceConfig(logSummaries: false));
    void frame(int buildUs, int rasterUs) {
      tester.platformDispatcher.onReportTimings!([
        FrameTiming(
          vsyncStart: 0,
          buildStart: 0,
          buildFinish: buildUs,
          rasterStart: buildUs,
          rasterFinish: buildUs + rasterUs,
          rasterFinishWallTime: buildUs + rasterUs,
        ),
      ]);
    }

    frame(7000, 1000); // 8 ms fits at 120 Hz.
    frame(8000, 2000); // 10 ms misses at 120 Hz.
    tester.view.display.refreshRate = 60;
    frame(8000, 2000); // 10 ms fits at 60 Hz.
    expect(monitor.calculateStats().totalFrames, 3);
    expect(monitor.calculateStats().jankCount, 1);
    expect(monitor.getSessionStats().jankCount, 1);
    expect(monitor.config.targetFrameTimeMs, closeTo(1000 / 60, .001));
    monitor.dispose();
  });
}
