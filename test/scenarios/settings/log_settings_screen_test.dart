// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart'
    show logCleanupServiceProvider;
import 'package:unboundchat/features/settings/presentation/screens/log_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';
import 'package:unboundchat/services/logging/log_cleanup_service.dart'
    show LogCleanupService, LogStats;
import 'package:unboundchat/services/logging/performance_models.dart';
import 'package:unboundchat/services/logging/performance_monitor_service.dart';

import '../_harness/scenario_harness.dart';

final class _NoOpPerformanceMonitor extends PerformanceMonitorService {
  final updates = <PerformanceConfig>[];

  @override
  PerformanceStats getSessionStats() => PerformanceStats.empty;

  @override
  void updateConfig(PerformanceConfig config) {
    updates.add(config);
  }

  @override
  void dispose() {}
}

final class _NoOpLogCleanupService extends LogCleanupService {
  @override
  Future<LogStats> getLogStats() async => LogStats.empty();
}

void main() {
  group('LogSettingsScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets(
      'performance setting persists and reaches the scoped monitor service',
      (tester) async {
        final monitor = _NoOpPerformanceMonitor();
        final (overrides: overrides, db: db) = createTestOverrides();
        addTearDown(db.close);

        await pumpScreen(
          tester,
          child: const LogSettingsScreen(),
          overrides: [
            ...overrides,
            ...streamOverrides(),
            logCleanupServiceProvider.overrideWithValue(
              _NoOpLogCleanupService(),
            ),
            performanceMonitorServiceProvider.overrideWithValue(monitor),
          ],
        );
        expectScreenRendered(tester, screenName: 'LogSettingsScreen');
        expectNoMissingLocalizationMarkers(
          tester,
          screenName: 'LogSettingsScreen',
        );

        final performanceToggle = find.widgetWithText(
          SettingsToggleRow,
          'Enable Performance Monitoring',
        );
        await tester.scrollUntilVisible(
          performanceToggle,
          500,
          scrollable: find.byType(Scrollable).first,
        );
        expect(performanceToggle, findsOneWidget);
        monitor.updates.clear();

        await tester.tap(performanceToggle);
        await tester.pump();

        expect(monitor.updates, hasLength(1));
        expect(monitor.updates.single.enabled, isFalse);
        final preferences = await SharedPreferences.getInstance();
        expect(preferences.getBool('perf_enabled'), isFalse);

        await drainAnimations(tester);
      },
    );
  });
}
