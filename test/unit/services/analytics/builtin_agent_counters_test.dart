// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/analytics/engagement_analytics_service.dart';
import 'package:unboundchat/services/analytics/hermes_pairing_analytics.dart';

import 'metrics_test_support.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const families = [
  'web',
  'browser',
  'files',
  'documents',
  'media',
  'code',
  'ssh',
  'google',
  'mcp',
  'memory',
  'skills',
  'tasks',
  'schedule',
  'delegate',
  'core',
];
final features = [
  for (final family in families)
    for (final origin in ['auto', 'asked']) 'tool_${family}_$origin',
  for (final route in ['plain', 'agent', 'hermes', 'image']) 'chat_turn_$route',
  'run_inbox_opened',
  'browser_takeover_opened',
  'assistant_memory_opened',
  'assistant_skills_opened',
  'agent_settings_opened',
  'tasks_opened',
  'ssh_targets_opened',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(
    () => SharedPreferences.setMockInitialValues({
      'analytics_platform_fix_applied': true,
    }),
  );

  test(
    'every fixed feature is presence per installation per UTC day, including restarts',
    () async {
      var now = DateTime.utc(2026, 11, 15, 23, 59);
      final calls = <Map<String, dynamic>>[];
      final analytics = MetricsAnalytics();
      var service = metricsService(analytics, calls, clock: () => now);
      await service.initialize();
      await Future.wait([
        for (final name in features)
          for (var i = 0; i < 3; i++) service.recordFeature(name),
      ]);
      expect(calls, hasLength(features.length));
      expect(
        calls.every(
          (call) => call.keys.toSet().difference({
            'rpc',
            'p_device_id',
            'p_feature_name',
            'p_increment',
          }).isEmpty,
        ),
        isTrue,
      );
      service.dispose();
      service = metricsService(analytics, calls, clock: () => now);
      addTearDown(service.dispose);
      await service.initialize();
      for (final name in features) {
        await service.recordFeature(name);
      }
      expect(calls, hasLength(features.length));
      now = now.add(const Duration(minutes: 2));
      for (final name in features) {
        await service.recordFeature(name);
      }
      expect(calls, hasLength(features.length * 2));
      await service.recordFeature('mcp__SYNTHETIC_PRIVATE__tool');
      expect(jsonEncode(calls), isNot(contains('SYNTHETIC_PRIVATE')));
      analytics.consent(false);
      now = now.add(const Duration(days: 1));
      for (final name in features) {
        await service.recordFeature(name);
      }
      expect(calls, hasLength(features.length * 2));
    },
  );

  test('failed presence transport releases the UTC day claim', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    for (final feature in features) {
      var attempts = 0;
      var recorded = 0;
      final warnings = <Object?>[];
      final service = EngagementAnalyticsService(
        analytics: MetricsAnalytics(),
        emitRemotely: true,
        authIdentity: () => null,
        clock: () => DateTime.utc(2026, 11, 16),
        rpc: (_, parameters) async {
          if (++attempts == 1) throw const SocketException('offline');
          recorded++;
        },
        eventSink: (_, fields) {},
        warningSink: (_, error) => warnings.add(error),
      );
      await service.initialize();
      await service.recordFeature(feature);
      expect(warnings.whereType<SocketException>(), hasLength(1));
      expect(
        logs.join('\n'),
        contains('event=analytics.engagement_rpc.degraded'),
      );
      expect(logs.join('\n'), contains('operation=upsert_feature_usage'));
      logs.clear();
      await service.recordFeature(feature);
      await service.recordFeature(feature);
      expect(recorded, 1, reason: feature);
      service.dispose();
    }
  });

  test(
    'old server unknown-name refusal is content-free and never retries',
    () async {
      final calls = <Map<String, dynamic>>[];
      final logs = <Map<String, String>>[];
      final service = EngagementAnalyticsService(
        analytics: MetricsAnalytics(),
        emitRemotely: true,
        authIdentity: () => null,
        rpc: (name, parameters) async {
          calls.add(parameters);
          throw const PostgrestException(
            message: 'SYNTHETIC_PRIVATE',
            code: '22023',
          );
        },
        eventSink: (event, fields) => logs.add({
          'event': event.id,
          for (final entry in fields.entries) entry.key: entry.value.encoded,
        }),
        warningSink: (_, error) =>
            fail('Schema refusal must not render the server error'),
      );
      addTearDown(service.dispose);
      await service.initialize();
      for (var i = 0; i < 20; i++) {
        await service.recordFeature('tool_web_asked');
      }
      await service.recordAgentMilestone(
        'onboarding_choice',
        extra: {'choice': 'chat'},
      );
      await service.initialize();
      await service.recordAgentMilestone(
        'onboarding_choice',
        extra: {'choice': 'chat'},
      );
      expect(calls, hasLength(2));
      expect(
        logs.where((entry) => entry['result'] == 'unsupported_name'),
        hasLength(2),
      );
      expect(jsonEncode(logs), isNot(contains('SYNTHETIC_PRIVATE')));
    },
  );

  test(
    'first token has only fixed buckets and first three samples per route per UTC day',
    () async {
      var now = DateTime.utc(2026, 11, 15);
      final analytics = MetricsAnalytics();
      final events = <Map<String, String>>[];
      EngagementAnalyticsService create() => EngagementAnalyticsService(
        analytics: analytics,
        emitRemotely: true,
        clock: () => now,
        authIdentity: () => null,
        rpc: (_, parameters) async {},
        eventSink: (event, fields) => events.add({
          'event': event.id,
          for (final entry in fields.entries) entry.key: entry.value.encoded,
        }),
      );
      var service = create();
      await service.initialize();
      Future<void> record(String route, int ms, int tokens, int tools) =>
          service.recordFirstToken(
            route: route,
            provider: 'openrouter',
            elapsed: Duration(milliseconds: ms),
            promptTokens: tokens,
            toolCalls: tools,
          );
      for (final route in ['plain', 'agent']) {
        for (var i = 0; i < 8; i++) {
          await record(
            route,
            [500, 1500, 3000][i % 3],
            [500, 2000, 8000][i % 3],
            i % 3,
          );
        }
      }
      expect(events, hasLength(6));
      expect(events.first, {
        'event': 'chat.turn.first_token',
        'route': 'plain',
        'provider': 'openrouter',
        'firstTokenMs': '<1s',
        'promptTokens': '<1k',
        'toolCalls': '0',
      });
      expect(events[1]['firstTokenMs'], '1-2s');
      expect(events[2]['toolCalls'], '2+');
      service.dispose();
      service = create();
      addTearDown(service.dispose);
      await service.initialize();
      await record('plain', 99999, 99999, 9);
      expect(events, hasLength(6));
      now = now.add(const Duration(days: 1));
      await record('plain', 6000, 17000, 1);
      await record('plain', 9000, 17000, 2);
      expect(events[6]['firstTokenMs'], '4-8s');
      expect(events[7]['firstTokenMs'], '>8s');
      expect(events[7]['promptTokens'], '>16k');
      await service.recordFirstToken(
        route: 'SYNTHETIC_PRIVATE',
        provider: 'SYNTHETIC_PRIVATE',
        elapsed: Duration.zero,
        promptTokens: 0,
        toolCalls: 0,
      );
      analytics.consent(false);
      now = now.add(const Duration(days: 1));
      await record('plain', 0, 0, 0);
      expect(events, hasLength(8));
      expect(jsonEncode(events), isNot(contains('SYNTHETIC_PRIVATE')));
    },
  );

  for (final choice in ['chat', 'connect', 'cloud', 'api_key', 'skip']) {
    test('onboarding choice $choice is fixed and one shot', () async {
      final calls = <Map<String, dynamic>>[];
      final service = metricsService(MetricsAnalytics(), calls);
      addTearDown(service.dispose);
      await service.initialize();
      await service.recordAgentMilestone(
        'onboarding_choice',
        extra: {'choice': choice},
      );
      await service.recordAgentMilestone(
        'onboarding_choice',
        extra: {'choice': 'skip'},
      );
      expect(calls, hasLength(1));
      expect(calls.single['p_extra_data'], {'choice': choice});
    });
  }

  for (final mechanism in [
    'manual_hosted',
    'invite',
    'byoc',
    'simple',
    'add_code',
  ]) {
    test(
      'pairing $mechanism records both milestones with only its dimension',
      () async {
        final calls = <Map<String, dynamic>>[];
        final analytics = MetricsAnalytics();
        final service = metricsService(analytics, calls);
        addTearDown(service.dispose);
        await service.initialize();
        final pairing = HermesPairingAnalytics(analytics, service);
        pairing.started(mechanism);
        pairing.paired(mechanism);
        pairing.paired(mechanism);
        await pairing.settled;
        expect(calls.map((call) => call['p_milestone']), [
          'hermes_pair_started',
          'hermes_paired',
        ]);
        expect(
          calls.every(
            (call) =>
                jsonEncode(call['p_extra_data']) ==
                jsonEncode({'mechanism': mechanism}),
          ),
          isTrue,
        );
        analytics.consent(false);
        pairing.paired(mechanism);
        await pairing.settled;
        expect(calls, hasLength(2));
      },
    );
  }
}
