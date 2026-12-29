// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/hermes_pairing_analytics.dart';

import 'package:unboundchat/services/analytics/analytics_providers.dart';
import 'package:unboundchat/services/analytics/engagement_analytics_service.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';

import 'metrics_test_support.dart';
import '../../../helpers/service_failure_logs.dart';
import 'package:unboundchat/services/analytics/agent_funnel_pending.dart';

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test('milestone transport failures log without leaking the cause', () async {
    final failureLogs = captureServiceFailureLogs();
    SharedPreferences.setMockInitialValues({});
    final pending = AgentFunnelPending(
      enabled: () => true,
      send: (_) async => throw StateError('private-failure-content'),
      report: (_) {},
    );
    await pending.record('hermes_pair_started');
    expectServiceFailureLog(
      failureLogs,
      event: 'analytics.async_operation.degraded',
      source: 'agent_funnel_pending',
    );
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(
    () => SharedPreferences.setMockInitialValues({
      'analytics_platform_fix_applied': true,
    }),
  );

  test('only a new gateway after a local issuance claims pairing', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = MetricsAnalytics();
    final service = metricsService(analytics, calls);
    addTearDown(service.dispose);
    await service.initialize();
    final pairing = HermesPairingAnalytics(analytics, service);
    pairing.observed(['elsewhere']);
    await drainMetrics();
    expect(calls, isEmpty);
    pairing.issued(['elsewhere']);
    pairing.observed(['elsewhere']);
    await drainMetrics();
    expect(calls.map((call) => call['p_milestone']), ['hermes_pair_started']);
    pairing.observed(['elsewhere', 'new-local']);
    pairing.observed(['elsewhere', 'new-local']);
    await drainMetrics();
    expect(calls.map((call) => call['p_milestone']), [
      'hermes_pair_started',
      'hermes_paired',
    ]);
    expect(calls.toString(), isNot(contains('elsewhere')));
    expect(calls.toString(), isNot(contains('new-local')));
  });

  test(
    'startup observes paired gateways without an open management screen',
    () async {
      final calls = <Map<String, dynamic>>[];
      final analytics = MetricsAnalytics();
      final topology = StreamController<HermesCachedManagementTopology>();
      addTearDown(topology.close);
      late ProviderContainer container;
      final service = metricsService(
        analytics,
        calls,
        observeHermesPairing: () =>
            container.read(hermesPairingAnalyticsProvider),
      );
      addTearDown(service.dispose);
      container = ProviderContainer(
        overrides: [
          analyticsServiceProvider.overrideWithValue(analytics),
          engagementAnalyticsServiceProvider.overrideWithValue(service),
          hermesCachedManagementTopologyProvider.overrideWith(
            (ref) => topology.stream,
          ),
        ],
      );
      addTearDown(container.dispose);
      await service.initialize();
      container.read(hermesPairingAnalyticsProvider).issued([]);
      await drainMetrics();
      topology.add(
        HermesCachedManagementTopology([
          HermesCachedManagementGateway(
            gatewayId: 'new',
            availability: HermesManagementGatewayAvailability.available,
            recoveryBlocked: false,
            channels: const [],
          ),
        ]),
      );
      await drainMetrics();
      expect(service.hasMilestone('hermes_paired'), isTrue);
    },
  );

  test('local issuance snapshot survives a restart', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = MetricsAnalytics();
    final first = metricsService(analytics, calls);
    await first.initialize();
    HermesPairingAnalytics(analytics, first).issued(['old']);
    await drainMetrics();
    first.dispose();
    final next = metricsService(analytics, calls);
    addTearDown(next.dispose);
    await next.initialize();
    HermesPairingAnalytics(analytics, next).observed(['old', 'new']);
    await drainMetrics();
    expect(next.hasMilestone('hermes_paired'), isTrue);
  });
}
