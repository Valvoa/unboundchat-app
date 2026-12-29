// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'local verbosity changes create no remote rows or breadcrumbs',
    () async {
      SharedPreferences.setMockInitialValues({
        AnalyticsService.enabledPreferenceKey: true,
        'analytics_enabled_explicit': true,
      });
      final calls = <String>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (name, parameters) async {
          calls.add(name);
          return 'recorded';
        },
      );
      addTearDown(analytics.dispose);
      await analytics.initialize();
      calls.clear();
      final directory = await Directory.systemTemp.createTemp(
        'logging_remote_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final logger = AppLogger.forTesting(
        logFile: await File('${directory.path}/app_logs.txt').create(),
      );
      logger.installRemoteSink(analytics);
      final breadcrumbs = <String>[];
      logger.installBreadcrumbSink((message, {category, type, data}) {
        breadcrumbs.add(message);
      });

      logger.updateSettings(const LogSettings(troubleshootingEnabled: false));
      logger.event(
        LogEvents.syncEngineActivityTrace,
        fields: {'phase': LogValue.token('troubleshooting_off')},
      );
      logger.updateSettings(const LogSettings());
      logger.event(
        LogEvents.syncEngineActivityTrace,
        fields: {'phase': LogValue.token('troubleshooting_on')},
      );
      await logger.waitForPendingWrites();
      await Future<void>.delayed(Duration.zero);

      final exported = await logger.getLogContent();
      expect(exported, contains('event=settings.logging_mode.observed'));
      expect(exported, contains('troubleshootingEnabled=false'));
      expect(exported, contains('troubleshootingEnabled=true'));
      expect(exported, contains('phase=troubleshooting_on'));
      expect(exported, isNot(contains('phase=troubleshooting_off')));
      expect(calls, isEmpty);
      expect(breadcrumbs, isEmpty);
    },
  );
}
