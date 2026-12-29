// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart'
    as telemetry;
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final snapshot in [false, true]) {
    test(
      'fixed measurement reaches RPC with every field: snapshot=$snapshot',
      () async {
        final received = Completer<Map<String, dynamic>>();
        final target = snapshot
            ? 'settings.snapshot.observed'
            : 'chat.turn.first_token';
        final analytics = telemetry.AnalyticsService(
          emitRemotely: true,
          rpc: (_, parameters) async {
            if (parameters['p_event'] == target) received.complete(parameters);
            return 'recorded';
          },
        );
        await analytics.initialize();
        await analytics.setEnabled(true);
        addTearDown(analytics.dispose);
        final logger = AppLogger.instance;
        logger.installRemoteSink(analytics);
        addTearDown(logger.clearRemoteSink);
        final fields = snapshot
            ? settingsSnapshotFields(
                syncEnabled: true,
                appLockEnabled: false,
                appLockMode: 'disabled',
                lockOnBackground: true,
                analyticsEnabled: true,
                backupConfigured: false,
                scheduledBackupEnabled: false,
                agentNotificationsEnabled: true,
                agentSemanticMemoryEnabled: true,
                themeMode: 'dark',
                dynamicColorEnabled: true,
                plan: 'free',
                sshTargetsConfigured: true,
                googleConnectorLinked: true,
                mcpServersConfigured: true,
                schedulesActive: true,
                userSkillsPresent: true,
                memoryNotesPresent: true,
                browserSignedInSites: true,
                tasksOpen: true,
                projectsPresent: true,
              )
            : {
                'route': LogValue.token('agent'),
                'provider': LogValue.token('openrouter'),
                'firstTokenMs': LogValue.token('<1s'),
                'promptTokens': LogValue.token('>16k'),
                'toolCalls': LogValue.token('2+'),
              };
        logger.event(
          snapshot
              ? LogEvents.settingsSnapshotObserved
              : LogEvents.chatTurnFirstToken,
          fields: fields,
        );
        final row = await received.future;
        final sent = row['p_fields'] as Map;
        for (final entry in fields.entries) {
          expect(sent[entry.key], entry.value.encoded, reason: entry.key);
        }
        expect(sent.length, fields.length + 1);
      },
    );
  }

  test(
    'fixed event exceptions refuse extra content and do not widen ordinary events',
    () async {
      final calls = <Map<String, dynamic>>[];
      final analytics = telemetry.AnalyticsService(
        emitRemotely: true,
        rpc: (_, parameters) async {
          calls.add(parameters);
          return 'recorded';
        },
      );
      await analytics.initialize();
      await analytics.setEnabled(true);
      addTearDown(analytics.dispose);
      calls.clear();
      await analytics.logEvent(
        'chat.turn.first_token',
        fields: {
          'route': LogValue.token('agent'),
          'provider': LogValue.token('openrouter'),
          'firstTokenMs': LogValue.token('<1s'),
          'promptTokens': LogValue.token('<1k'),
          'toolCalls': LogValue.token('0'),
          'content': LogValue.token('SYNTHETIC_PRIVATE'),
        },
      );
      await analytics.logEvent(
        'settings.snapshot.observed',
        fields: {'content': LogValue.token('SYNTHETIC_PRIVATE')},
      );
      await analytics.logEvent(
        'chat.other.observed',
        fields: {'firstTokenMs': LogValue.token('<1s')},
      );
      expect(calls, isEmpty);
    },
  );
}
