// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Health state of the sync system
enum SyncHealthState {
  /// Sync is working normally
  healthy,

  /// Sync has had some failures but is recovering
  degraded,

  /// Sync is failing consistently, needs attention
  critical,

  /// Sync is not configured or disabled
  disabled,
}

/// Snapshot of sync health metrics
class SyncHealthSnapshot {
  /// Current health state
  final SyncHealthState state;

  /// Number of consecutive failed sync attempts
  final int consecutiveFailures;

  /// Total failed attempts since last success
  final int totalFailuresSinceSuccess;

  /// Time of last successful sync
  final DateTime? lastSuccessfulSync;

  /// Time of last failed sync attempt
  final DateTime? lastFailedAttempt;

  /// Current backoff duration (if in backoff)
  final Duration? currentBackoff;

  /// Whether the circuit breaker is currently tripped
  final bool circuitBreakerTripped;

  /// Human-readable status message
  final String statusMessage;

  const SyncHealthSnapshot({
    required this.state,
    required this.consecutiveFailures,
    required this.totalFailuresSinceSuccess,
    this.lastSuccessfulSync,
    this.lastFailedAttempt,
    this.currentBackoff,
    required this.circuitBreakerTripped,
    required this.statusMessage,
  });

  /// Time since last successful sync
  Duration? get timeSinceLastSuccess {
    if (lastSuccessfulSync == null) return null;
    return DateTime.now().difference(lastSuccessfulSync!);
  }

  /// Whether sync is in a healthy state
  bool get isHealthy => state == SyncHealthState.healthy;

  /// Whether sync needs attention
  bool get needsAttention =>
      state == SyncHealthState.critical || circuitBreakerTripped;

  @override
  String toString() =>
      'SyncHealth($state, failures: $consecutiveFailures, '
      'lastSuccess: $lastSuccessfulSync)';
}

/// Monitor for tracking sync system health
///
/// Provides observability into sync operations:
/// - Tracks consecutive failures
/// - Monitors circuit breaker state
/// - Calculates health state
/// - Exposes metrics for analytics/UI
class SyncHealthMonitor {
  SyncHealthMonitor();

  /// Stream controller for health updates
  final _healthController = StreamController<SyncHealthSnapshot>.broadcast();

  /// Stream of health updates
  Stream<SyncHealthSnapshot> get healthStream => _healthController.stream;

  // Metrics
  int _consecutiveFailures = 0;
  int _totalFailuresSinceSuccess = 0;
  DateTime? _lastSuccessfulSync;
  DateTime? _lastFailedAttempt;
  bool _circuitBreakerTripped = false;
  Duration? _currentBackoff;
  bool _isDisabled = false;

  // Thresholds for health states
  static const int _degradedThreshold = 3;
  static const int _criticalThreshold = 10;

  /// Record a successful sync operation
  void recordSuccess() {
    final previousState = _calculateHealthState();
    final hadFailures = _consecutiveFailures > 0;
    final failureCount = _consecutiveFailures;

    _consecutiveFailures = 0;
    _totalFailuresSinceSuccess = 0;
    _lastSuccessfulSync = DateTime.now();
    _circuitBreakerTripped = false;
    _currentBackoff = null;

    final newState = _calculateHealthState();
    _notifyHealthChange();

    if (hadFailures) {
      AppLogger.instance.event(
        LogEvents.syncEngineActivityObserved,
        fields: {
          'step': LogValue.token('recovered'),
          'failureCount': LogValue.count(failureCount),
          'previousState': LogValue.name(previousState),
          'state': LogValue.name(newState),
        },
      );
    } else {
      AppLogger.instance.event(
        LogEvents.syncEngineActivityTrace,
        fields: {
          'step': LogValue.token('success'),
          'state': LogValue.name(newState),
        },
      );
    }
  }

  /// Record a failed sync operation
  void recordFailure({String? reason}) {
    final previousState = _calculateHealthState();
    _consecutiveFailures++;
    _totalFailuresSinceSuccess++;
    _lastFailedAttempt = DateTime.now();

    final newState = _calculateHealthState();
    _notifyHealthChange();

    // Log at appropriate level based on severity
    if (_consecutiveFailures >= _criticalThreshold) {
      AppLogger.instance.event(
        LogEvents.syncEngineActivityDegraded,
        fields: {
          'step': LogValue.token('critical_failure'),
          'failureCount': LogValue.count(_consecutiveFailures),
          'previousState': LogValue.name(previousState),
          'state': LogValue.name(newState),
          'hasReason': LogValue.flag(reason != null),
          if (_lastSuccessfulSync != null)
            'sinceSuccessMs': LogValue.elapsed(
              DateTime.now().difference(_lastSuccessfulSync!),
            ),
        },
      );
    } else if (_consecutiveFailures >= _degradedThreshold) {
      AppLogger.instance.event(
        LogEvents.syncEngineActivityObserved,
        fields: {
          'step': LogValue.token('degraded_failure'),
          'failureCount': LogValue.count(_consecutiveFailures),
          'previousState': LogValue.name(previousState),
          'state': LogValue.name(newState),
          'hasReason': LogValue.flag(reason != null),
          if (_lastSuccessfulSync != null)
            'sinceSuccessMs': LogValue.elapsed(
              DateTime.now().difference(_lastSuccessfulSync!),
            ),
        },
      );
    } else {
      AppLogger.instance.event(
        LogEvents.syncEngineActivityTrace,
        fields: {
          'step': LogValue.token('failure'),
          'failureCount': LogValue.count(_consecutiveFailures),
          'previousState': LogValue.name(previousState),
          'state': LogValue.name(newState),
          'hasReason': LogValue.flag(reason != null),
        },
      );
    }
  }

  /// Record that the circuit breaker has tripped
  void recordCircuitBreakerTripped(Duration backoffDuration) {
    _circuitBreakerTripped = true;
    _currentBackoff = backoffDuration;

    _notifyHealthChange();

    AppLogger.instance.event(
      LogEvents.syncEngineActivityDegraded,
      fields: {
        'step': LogValue.token('circuit_breaker_tripped'),
        'backoffMs': LogValue.elapsed(backoffDuration),
      },
    );
  }

  /// Record that the circuit breaker has reset
  void recordCircuitBreakerReset() {
    _circuitBreakerTripped = false;
    _currentBackoff = null;

    _notifyHealthChange();

    AppLogger.instance.event(
      LogEvents.syncEngineActivityObserved,
      fields: {'step': LogValue.token('circuit_breaker_reset')},
    );
  }

  /// Mark sync as disabled
  void setDisabled(bool disabled) {
    _isDisabled = disabled;
    _notifyHealthChange();
  }

  /// Reset all metrics (e.g., on logout)
  void reset() {
    _consecutiveFailures = 0;
    _totalFailuresSinceSuccess = 0;
    _lastSuccessfulSync = null;
    _lastFailedAttempt = null;
    _circuitBreakerTripped = false;
    _currentBackoff = null;
    _isDisabled = false;

    _notifyHealthChange();

    AppLogger.instance.event(
      LogEvents.syncEngineActivityTrace,
      fields: {'step': LogValue.token('metrics_reset')},
    );
  }

  /// Get current health snapshot
  SyncHealthSnapshot getSnapshot() {
    return SyncHealthSnapshot(
      state: _calculateHealthState(),
      consecutiveFailures: _consecutiveFailures,
      totalFailuresSinceSuccess: _totalFailuresSinceSuccess,
      lastSuccessfulSync: _lastSuccessfulSync,
      lastFailedAttempt: _lastFailedAttempt,
      currentBackoff: _currentBackoff,
      circuitBreakerTripped: _circuitBreakerTripped,
      statusMessage: _getStatusMessage(),
    );
  }

  /// Calculate current health state
  SyncHealthState _calculateHealthState() {
    if (_isDisabled) return SyncHealthState.disabled;

    if (_circuitBreakerTripped) return SyncHealthState.critical;

    if (_consecutiveFailures >= _criticalThreshold) {
      return SyncHealthState.critical;
    }

    if (_consecutiveFailures >= _degradedThreshold) {
      return SyncHealthState.degraded;
    }

    return SyncHealthState.healthy;
  }

  /// Get human-readable status message
  String _getStatusMessage() {
    if (_isDisabled) return 'Sync disabled';

    if (_circuitBreakerTripped) {
      final minutes = _currentBackoff?.inMinutes ?? 5;
      return 'Sync paused for $minutes minutes due to repeated failures';
    }

    if (_consecutiveFailures >= _criticalThreshold) {
      return 'Sync failing repeatedly ($_consecutiveFailures failures)';
    }

    if (_consecutiveFailures >= _degradedThreshold) {
      return 'Sync experiencing issues ($_consecutiveFailures failures)';
    }

    if (_lastSuccessfulSync == null) {
      return 'Waiting for first sync';
    }

    final timeSince = DateTime.now().difference(_lastSuccessfulSync!);
    if (timeSince.inHours > 24) {
      return 'Last sync: ${timeSince.inDays} days ago';
    } else if (timeSince.inHours > 0) {
      return 'Last sync: ${timeSince.inHours} hours ago';
    } else if (timeSince.inMinutes > 0) {
      return 'Last sync: ${timeSince.inMinutes} minutes ago';
    } else {
      return 'Sync healthy';
    }
  }

  /// Notify listeners of health change
  void _notifyHealthChange() {
    if (!_healthController.isClosed) {
      _healthController.add(getSnapshot());
    }
  }

  /// Dispose of resources
  void dispose() {
    _healthController.close();
  }
}

/// Provider for sync health monitor
final syncHealthMonitorProvider = Provider<SyncHealthMonitor>((ref) {
  final monitor = SyncHealthMonitor();
  ref.onDispose(monitor.dispose);
  return monitor;
});

/// Provider for current sync health snapshot
final syncHealthSnapshotProvider = StreamProvider<SyncHealthSnapshot>((ref) {
  final monitor = ref.watch(syncHealthMonitorProvider);

  // Return stream with initial value
  return monitor.healthStream.asBroadcastStream()
    ..listen((_) {}); // Keep stream alive
});
