// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:developer' as developer;
import 'dart:ui' show FrameTiming;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/navigation/navigation_diagnostics.dart';
import 'package:unboundchat/core/performance/ui_work_context.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/performance_models.dart';
import 'package:unboundchat/services/logging/performance_monitor_service.dart';

void main() {
  testWidgets('the jank line names the frame route and overlapping work', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    addTearDown(UiWorkContext.reset);
    final monitor = PerformanceMonitorService();
    addTearDown(monitor.dispose);
    await monitor.initialize();
    monitor.updateConfig(const PerformanceConfig(logSummaries: false));
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        navigatorObservers: [DiagnosticNavigationObserver('workspace')],
        home: const SizedBox(),
      ),
    );
    unawaited(
      navigator.currentState!.push(
        MaterialPageRoute<void>(
          settings: const RouteSettings(name: '/chat/42'),
          builder: (_) => const SizedBox(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final start = developer.Timeline.now;
    UiWorkContext.record(
      UiWorkKind.listProjection,
      start: start - 35000,
      end: start - 5000,
    );
    UiWorkContext.record(
      UiWorkKind.transcriptQuery,
      start: start,
      end: start + 40000,
    );
    // This ran after the frame. Delayed timing callbacks must not blame it.
    UiWorkContext.record(
      UiWorkKind.syncApply,
      start: start + 200000,
      end: start + 250000,
    );
    tester.platformDispatcher.onReportTimings!([
      FrameTiming(
        vsyncStart: start,
        buildStart: start,
        buildFinish: start + 80000,
        rasterStart: start + 80000,
        rasterFinish: start + 81000,
        rasterFinishWallTime: start + 81000,
      ),
    ]);
    final line = logs.lastWhere(
      (line) => line.contains('event=performance.frame_jank.degraded'),
    );
    expect(line, contains('topRouteKind=chat'));
    expect(line, contains('uiWork1=transcript_query'));
    expect(line, contains('uiWork1Ms=40'));
    expect(line, contains('uiWork2=list_projection'));
    expect(line, contains('uiWork2Ms=30'));
    expect(line, isNot(contains('sync_apply')));
    expect(line, isNot(contains('/chat/42')));
    monitor.dispose();
  });
}
