// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/async/bounded.dart';
import '../../features/hermes/hermes_messenger_provider.dart';
import '../logging/log_events.dart';
import 'analytics_providers.dart';
import 'analytics_service.dart';
import 'engagement_analytics_service.dart';

/// Keeps the gateway comparison on this installation, outside telemetry.
final class HermesPairingAnalytics {
  HermesPairingAnalytics(this.analytics, this.engagement);

  final AnalyticsService analytics;
  final EngagementAnalyticsService engagement;
  Future<void> _tail = Future.value();
  int _revision = 0;

  /// Completion of already queued observations, useful to deterministic callers.
  Future<void> get settled => _tail;
  static const _baselineKey = 'analytics_hermes_pair_baseline';

  void _enqueue(Future<void> Function(int revision) action) {
    final revision = _revision;
    final work = _tail.then((_) => action(revision));
    _tail = work.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.analyticsAsyncOperationTimedOut
              : LogEvents.analyticsAsyncOperationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'hermes_pairing_analytics',
            operation: 'enqueue',
            category: 'analytics',
          ),
        );

        // runDetachedAction owns the content-free persistence diagnostic.
      },
    );
    runDetachedAction(
      event: LogEvents.analyticsEngagementRpcDegraded,
      action: () => work,
    );
  }

  /// Fences snapshots captured under withdrawn consent.
  void withdraw() => _revision++;

  bool _current(int revision) => revision == _revision && analytics.isEnabled;

  /// Explicit local pairing paths do not depend on a remote topology refresh.
  void started(String mechanism) {
    if (!analytics.isEnabled) return;
    _enqueue((revision) async {
      if (!_current(revision)) return;
      await engagement.recordAgentMilestone(
        'hermes_pair_started',
        extra: {'mechanism': mechanism},
      );
    });
  }

  void paired(String mechanism) {
    if (!analytics.isEnabled) return;
    _enqueue((revision) async {
      if (!_current(revision)) return;
      await engagement.recordAgentMilestone(
        'hermes_pair_started',
        extra: {'mechanism': mechanism},
      );
      if (!_current(revision)) return;
      await engagement.recordAgentMilestone(
        'hermes_paired',
        extra: {'mechanism': mechanism},
      );
    });
  }

  /// Called only for a confirmed issuance, before its following refresh.
  void issued(Iterable<String> gatewayIds) {
    if (!analytics.isEnabled) return;
    final snapshot = gatewayIds.toSet().toList();
    _enqueue((revision) async {
      if (!_current(revision) || engagement.hasMilestone('hermes_paired')) {
        return;
      }
      await engagement.recordAgentMilestone(
        'hermes_pair_started',
        extra: {'mechanism': 'simple'},
      );
      final prefs = await SharedPreferences.getInstance();
      if (!_current(revision)) return;
      if (!await prefs.setStringList(_baselineKey, snapshot)) {
        throw StateError('Pairing snapshot unavailable');
      }
    });
  }

  /// A device with no issuance snapshot can never claim somebody else's setup.
  void observed(Iterable<String> gatewayIds) {
    if (!analytics.isEnabled) return;
    final observed = gatewayIds.toSet();
    _enqueue((revision) async {
      if (!_current(revision) || engagement.hasMilestone('hermes_paired')) {
        return;
      }
      final prefs = await SharedPreferences.getInstance();
      final baseline = prefs.getStringList(_baselineKey);
      if (!_current(revision) || baseline == null) return;
      if (observed.difference(baseline.toSet()).isEmpty) return;
      // The issuance trigger was persisted before this comparison was queued.
      await engagement.recordAgentMilestone(
        'hermes_paired',
        extra: {'mechanism': 'simple'},
      );
    });
  }
}

/// Shared across management screen lifetimes; never transports gateway ids.
final Provider<HermesPairingAnalytics> hermesPairingAnalyticsProvider =
    Provider<HermesPairingAnalytics>((ref) {
      final analytics = ref.watch(analyticsServiceProvider);
      final pairing = HermesPairingAnalytics(
        analytics,
        ref.watch(engagementAnalyticsServiceProvider),
      );
      final remove = analytics.addConsentListener((enabled, epoch) {
        if (!enabled) pairing.withdraw();
      });
      // Startup owns this subscription even with no management screen mounted.
      // A Ref listener pauses when this read-only service has no UI listeners.
      final topology = ref.container.listen(
        hermesCachedManagementTopologyProvider,
        (_, next) {
          if (next case AsyncData(:final value)) {
            pairing.observed(
              value.gateways.map((gateway) => gateway.gatewayId),
            );
          }
        },
        fireImmediately: true,
      );
      ref.onDispose(topology.close);
      ref.onDispose(remove);
      return pairing;
    });
