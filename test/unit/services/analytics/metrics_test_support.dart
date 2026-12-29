// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/engagement_analytics_service.dart';

/// A content-free transport and live consent switch for funnel tests.
class MetricsAnalytics extends AnalyticsService {
  bool enabled = true;
  final _listeners = <void Function(bool, int)>{};
  @override
  bool get isEnabled => enabled;
  @override
  String get deviceId => 'test-installation';
  @override
  String get appVersion => '1.5.170+555';
  @override
  String get osVersion => 'test';
  @override
  void Function() addConsentListener(void Function(bool, int) listener) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  void consent(bool value) {
    enabled = value;
    for (final listener in List.of(_listeners)) {
      listener(value, 1);
    }
  }
}

EngagementAnalyticsService metricsService(
  MetricsAnalytics analytics,
  List<Map<String, dynamic>> calls, {
  Future<dynamic> Function(String, Map<String, dynamic>)? rpc,
  DateTime Function()? clock,
  void Function()? observeHermesPairing,
}) => EngagementAnalyticsService(
  analytics: analytics,
  emitRemotely: true,
  authIdentity: () => null,
  clock: clock,
  observeHermesPairing: observeHermesPairing,
  eventSink: (event, fields) {},
  warningSink: (message, error) {},
  rpc: (name, parameters) async {
    calls.add({'rpc': name, ...parameters});
    return rpc == null ? null : await rpc(name, parameters);
  },
);

Future<void> drainMetrics() async {
  for (var i = 0; i < 25; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}
