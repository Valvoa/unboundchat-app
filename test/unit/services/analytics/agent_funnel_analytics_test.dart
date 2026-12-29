// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/agent_funnel_pending.dart';

import 'metrics_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(
    () => SharedPreferences.setMockInitialValues({
      'analytics_platform_fix_applied': true,
    }),
  );

  test('new milestones accept no metadata and deduplicate', () async {
    final calls = <Map<String, dynamic>>[];
    final service = metricsService(MetricsAnalytics(), calls);
    addTearDown(service.dispose);
    await service.initialize();
    for (final name in agentFunnelMilestones.where(
      (name) => name != 'onboarding_choice',
    )) {
      for (final extra in <Map<String, dynamic>>[
        {},
        {'provider': 'openAi'},
        {'content': 'private'},
      ]) {
        await service.recordAgentMilestone(name, extra: extra);
      }
    }
    await service.recordAgentMilestone('unknown');
    expect(calls, isEmpty);
    for (final name in agentFunnelMilestones.where(
      (name) => name != 'onboarding_choice',
    )) {
      await service.recordAgentMilestone(name);
      await service.recordAgentMilestone(name);
      expect(service.hasMilestone(name), isTrue);
    }
    expect(calls, hasLength(3));
    expect(calls.every((call) => call['p_extra_data'] == null), isTrue);
  });

  test('failed RPC persists and retries on next initialization', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = MetricsAnalytics();
    final first = metricsService(
      analytics,
      calls,
      rpc: (_, parameters) async => throw StateError('offline'),
    );
    await first.initialize();
    await first.recordAgentMilestone('hermes_pair_started');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(AgentFunnelPending.pendingKey), [
      'hermes_pair_started',
    ]);
    expect(first.hasMilestone('hermes_pair_started'), isFalse);
    first.dispose();
    final next = metricsService(analytics, calls);
    addTearDown(next.dispose);
    await next.initialize();
    expect(calls, hasLength(2));
    expect(next.hasMilestone('hermes_pair_started'), isTrue);
    expect(prefs.getStringList(AgentFunnelPending.pendingKey), isEmpty);
  });

  test('next successful RPC retries a failed one-shot trigger', () async {
    final calls = <Map<String, dynamic>>[];
    var offline = true;
    final service = metricsService(
      MetricsAnalytics(),
      calls,
      rpc: (_, parameters) async {
        if (offline) throw StateError('offline');
      },
    );
    addTearDown(service.dispose);
    await service.initialize();
    await service.recordAgentMilestone('hermes_first_message');
    offline = false;
    await service.recordFeature('web_search');
    await drainMetrics();
    expect(service.hasMilestone('hermes_first_message'), isTrue);
    expect(calls, hasLength(3));
  });

  test(
    'consent off records and retries nothing; withdrawal clears pending',
    () async {
      final calls = <Map<String, dynamic>>[];
      final analytics = MetricsAnalytics();
      final service = metricsService(
        analytics,
        calls,
        rpc: (_, parameters) async => throw StateError('offline'),
      );
      addTearDown(service.dispose);
      await service.initialize();
      await service.recordAgentMilestone('hermes_pair_started');
      final beforeWithdrawal = await SharedPreferences.getInstance();
      await beforeWithdrawal.setStringList('analytics_hermes_pair_baseline', [
        'local-only',
      ]);
      analytics.consent(false);
      await drainMetrics();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey(AgentFunnelPending.pendingKey), isFalse);
      expect(prefs.containsKey('analytics_hermes_pair_baseline'), isFalse);
      await service.recordAgentMilestone('hermes_paired');
      await service.recordFeature('hermes_message');
      await service.initialize();
      expect(calls, hasLength(1));
      final restart = metricsService(analytics, calls);
      addTearDown(restart.dispose);
      await restart.initialize();
      expect(calls, hasLength(1));
    },
  );

  test(
    'startup with consent off discards saved pending triggers without retry',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(AgentFunnelPending.pendingKey, [
        'hermes_pair_started',
        'hermes_first_message',
      ]);
      await prefs.setStringList('analytics_hermes_pair_baseline', [
        'local-only',
      ]);
      final analytics = MetricsAnalytics()..enabled = false;
      final calls = <Map<String, dynamic>>[];
      final service = metricsService(analytics, calls);
      addTearDown(service.dispose);
      await service.initialize();
      await service.recordAgentMilestone('hermes_first_message');
      expect(calls, isEmpty);
      expect(prefs.containsKey(AgentFunnelPending.pendingKey), isFalse);
      expect(prefs.containsKey('analytics_hermes_pair_baseline'), isFalse);
    },
  );

  test('withdrawal fences an in-flight acceptance and later opt-in', () async {
    final response = Completer<void>();
    final calls = <Map<String, dynamic>>[];
    final analytics = MetricsAnalytics();
    final service = metricsService(
      analytics,
      calls,
      rpc: (_, parameters) => response.future,
    );
    addTearDown(service.dispose);
    await service.initialize();
    final recording = service.recordAgentMilestone('hermes_first_message');
    await drainMetrics();
    analytics.consent(false);
    response.complete();
    await recording;
    await drainMetrics();
    analytics.consent(true);
    await service.initialize();
    expect(calls, hasLength(1));
    expect(service.hasMilestone('hermes_first_message'), isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey(AgentFunnelPending.pendingKey), isFalse);
  });

  test('accepted sends count first message once and the day once', () async {
    final calls = <Map<String, dynamic>>[];
    final service = metricsService(MetricsAnalytics(), calls);
    addTearDown(service.dispose);
    await service.initialize();
    service.recordHermesAcceptedDetached();
    service.recordHermesAcceptedDetached();
    await drainMetrics();
    expect(
      calls.where((call) => call['p_milestone'] == 'hermes_first_message'),
      hasLength(1),
    );
    expect(
      calls.where((call) => call['p_feature_name'] == 'hermes_message'),
      hasLength(1),
    );
  });

  test('agent and Hermes counters send one RPC per UTC day', () async {
    final calls = <Map<String, dynamic>>[];
    var now = DateTime.utc(2026, 10, 20, 23, 59);
    var fail = true;
    final service = metricsService(
      MetricsAnalytics(),
      calls,
      clock: () => now,
      rpc: (name, _) async {
        if (name == 'upsert_feature_usage' && fail) {
          throw StateError('offline');
        }
      },
    );
    addTearDown(service.dispose);
    await service.initialize();
    List<Object?> sent(String feature) => [
      for (final call in calls)
        if (call['p_feature_name'] == feature) call['p_feature_name'],
    ];

    await service.recordFeature('agent_mode');
    fail = false;
    await Future.wait([
      for (var i = 0; i < 5; i++) service.recordFeature('agent_mode'),
    ]);
    expect(sent('agent_mode'), hasLength(2), reason: 'a failure retries once');
    await service.recordFeature('agent_mode');
    expect(sent('agent_mode'), hasLength(2));

    now = DateTime.utc(2026, 10, 21, 0, 1);
    await service.recordFeature('agent_mode');
    expect(sent('agent_mode'), hasLength(3));

    await service.recordFeature('voice_input');
    await service.recordFeature('voice_input');
    expect(sent('voice_input'), hasLength(2), reason: 'other features count');
  });
}
