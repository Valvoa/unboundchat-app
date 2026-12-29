// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:math' show Random, min;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../analytics/supabase_config.dart';
import '../battery/battery_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'sync_health_monitor.dart';

/// Service to check actual Supabase server connectivity
///
/// Unlike simple network connectivity checks, this verifies that we can
/// actually reach the Supabase server. This is important because:
/// - Internet may be available but Supabase might be down
/// - DNS might fail for the specific Supabase domain
/// - Firewall/proxy might block Supabase specifically
class SupabaseConnectivityService {
  final BatteryService _battery;
  final SyncHealthMonitor _healthMonitor;

  SupabaseConnectivityService({
    required BatteryService batteryService,
    required SyncHealthMonitor healthMonitor,
  }) : _battery = batteryService,
       _healthMonitor = healthMonitor;

  /// Random instance for jitter calculation
  final _random = Random();

  /// Cache the last connectivity check result to avoid excessive pings
  bool _lastCheckResult = true;
  DateTime? _lastCheckTime;

  /// Minimum interval between actual connectivity checks (seconds)
  static const _checkIntervalSeconds = 10;

  /// Timeout for connectivity check (milliseconds)
  static const _checkTimeoutMs = 5000;

  /// Consecutive failure count for exponential backoff
  int _consecutiveFailures = 0;

  /// Maximum backoff interval (5 minutes)
  static const _maxBackoffSeconds = 300;

  /// Minimum backoff after first failure (30 seconds)
  static const _minBackoffSeconds = 30;

  /// Jitter factor (0.0 - 1.0) - adds randomness up to this fraction of backoff
  static const _jitterFactor = 0.3;

  /// Circuit breaker: stop retrying after this many consecutive failures
  static const int _circuitBreakerThreshold = 20;

  /// Circuit breaker cooldown before allowing another check
  static const Duration _circuitBreakerCooldown = Duration(minutes: 10);

  /// Whether the circuit breaker has tripped
  bool _circuitBreakerTripped = false;

  /// When the circuit breaker tripped
  DateTime? _circuitBreakerTrippedAt;

  /// Calculate backoff with jitter to prevent thundering herd
  ///
  /// Uses exponential backoff (30s, 60s, 120s, 240s, 300s max) with
  /// random jitter (+/- 30%) to spread out retry attempts across devices.
  int _calculateBackoffWithJitter() {
    // Clamp exponent to prevent int64 overflow (2^4=16, 30*16=480 > 300 cap)
    final clampedExponent = (_consecutiveFailures - 1).clamp(0, 4);
    final baseBackoff = min(
      _minBackoffSeconds * (1 << clampedExponent),
      _maxBackoffSeconds,
    );
    // Add jitter: random value between -30% and +30% of base backoff
    final jitter =
        (baseBackoff * _jitterFactor * (2 * _random.nextDouble() - 1)).round();
    return baseBackoff + jitter;
  }

  /// Check if Supabase server is reachable
  ///
  /// Uses a lightweight health check to verify connectivity.
  /// Results are cached for [_checkIntervalSeconds] to avoid excessive pings.
  /// Implements exponential backoff with jitter after consecutive failures
  /// to prevent excessive connection attempts during outages.
  ///
  /// Returns true if Supabase is reachable, false otherwise.
  Future<bool> isSupabaseReachable({bool forceCheck = false}) async {
    // Circuit breaker: after threshold failures, stop checking until
    // network changes or cooldown expires
    if (!forceCheck && _circuitBreakerTripped) {
      if (_circuitBreakerTrippedAt != null &&
          DateTime.now().difference(_circuitBreakerTrippedAt!) <
              _circuitBreakerCooldown) {
        return false;
      }
      // Cooldown expired, allow one check
      AppLogger.instance.event(
        LogEvents.syncConnectivityObserved,
        fields: {'step': LogValue.token('cooldown_expired')},
      );
    }

    // Check if we're in backoff period (exponential with jitter)
    if (!forceCheck && _consecutiveFailures > 0 && _lastCheckTime != null) {
      var backoffSeconds = _calculateBackoffWithJitter();

      // On low battery with repeated failures, double the backoff
      final batteryInfo = _battery.lastKnownInfo;
      if (batteryInfo.shouldReduceSyncAggressiveness &&
          _consecutiveFailures > 3) {
        backoffSeconds = backoffSeconds * 2;
      }

      final elapsed = DateTime.now().difference(_lastCheckTime!).inSeconds;
      if (elapsed < backoffSeconds) {
        // Still in backoff period, return cached failure
        return _lastCheckResult;
      }
    }

    // Return cached success if recent enough (original 10s logic)
    if (!forceCheck &&
        _lastCheckResult == true &&
        _lastCheckTime != null &&
        DateTime.now().difference(_lastCheckTime!).inSeconds <
            _checkIntervalSeconds) {
      return _lastCheckResult;
    }

    try {
      // Try to reach Supabase with a minimal request
      // We use the configured Supabase URL for a simple TCP check
      final uri = Uri.parse(SupabaseConfig.supabaseUrl);

      // Simple TCP connection test to the Supabase host
      final socket = await Socket.connect(
        uri.host,
        uri.port == 0 ? 443 : uri.port,
        timeout: const Duration(milliseconds: _checkTimeoutMs),
      );
      await socket.close();

      final wasTripped = _circuitBreakerTripped;
      _consecutiveFailures = 0; // Reset on success
      _circuitBreakerTripped = false;
      _lastCheckResult = true;
      _lastCheckTime = DateTime.now();

      if (wasTripped) {
        AppLogger.instance.event(
          LogEvents.syncConnectivityObserved,
          fields: {'step': LogValue.token('reachable_after_trip')},
        );
        _healthMonitor.recordCircuitBreakerReset();
      }

      AppLogger.instance.event(
        LogEvents.syncConnectivityTrace,
        fields: {'step': LogValue.token('reachable')},
      );
      return true;
    } on SocketException catch (e) {
      _recordFailure(e.message);
      return false;
    } on TimeoutException {
      _recordFailure('timeout');
      return false;
    } catch (e) {
      _recordFailure('$e');
      return false;
    }
  }

  /// Record a connectivity failure with circuit breaker logic
  void _recordFailure(String reason) {
    _consecutiveFailures++;
    _lastCheckResult = false;
    _lastCheckTime = DateTime.now();

    // Trip circuit breaker after threshold
    if (_consecutiveFailures >= _circuitBreakerThreshold &&
        !_circuitBreakerTripped) {
      _circuitBreakerTripped = true;
      _circuitBreakerTrippedAt = DateTime.now();
      AppLogger.instance.event(
        LogEvents.syncConnectivityDegraded,
        fields: {
          'step': LogValue.token('circuit_breaker_tripped'),
          'failureCount': LogValue.count(_consecutiveFailures),
          'backoffMs': LogValue.elapsed(_circuitBreakerCooldown),
        },
      );
      _healthMonitor.recordCircuitBreakerTripped(_circuitBreakerCooldown);
    } else if (_circuitBreakerTripped) {
      // Already tripped — silently refresh cooldown so we don't
      // retry every 30 seconds after the first cooldown expires
      _circuitBreakerTrippedAt = DateTime.now();
    }

    final nextBackoff = _calculateBackoffWithJitter();
    AppLogger.instance.event(
      LogEvents.syncConnectivityTrace,
      fields: {
        'step': LogValue.token('unreachable'),
        'failureCount': LogValue.count(_consecutiveFailures),
        'backoffMs': LogValue.elapsed(Duration(seconds: nextBackoff)),
        'timedOut': LogValue.flag(reason == 'timeout'),
      },
    );
  }

  /// Mark connectivity as failed (call when auth errors occur)
  ///
  /// This immediately updates the cached result without making a network call,
  /// useful when we've already discovered connectivity issues through errors.
  void markUnreachable() {
    _consecutiveFailures++;
    _lastCheckResult = false;
    _lastCheckTime = DateTime.now();
    AppLogger.instance.event(
      LogEvents.syncConnectivityTrace,
      fields: {
        'step': LogValue.token('auth_unreachable'),
        'failureCount': LogValue.count(_consecutiveFailures),
      },
    );
  }

  /// Check if currently in backoff period
  ///
  /// Returns true if we're waiting before the next connectivity check.
  bool get isInBackoff {
    if (_consecutiveFailures == 0) return false;
    if (_lastCheckTime == null) return false;
    // Clamp exponent to prevent int64 overflow
    final clampedExponent = (_consecutiveFailures - 1).clamp(0, 4);
    final backoffSeconds = min(
      _minBackoffSeconds * (1 << clampedExponent),
      _maxBackoffSeconds,
    );
    return DateTime.now().difference(_lastCheckTime!).inSeconds <
        backoffSeconds;
  }

  /// Get the current consecutive failure count (for diagnostics)
  int get consecutiveFailures => _consecutiveFailures;

  /// Clear the cached connectivity state
  ///
  /// Useful when network status changes (e.g., WiFi reconnected)
  void clearCache() {
    _lastCheckTime = null;
    _consecutiveFailures = 0; // Reset backoff on cache clear
    _resetCircuitBreaker();
    AppLogger.instance.event(
      LogEvents.syncConnectivityTrace,
      fields: {'step': LogValue.token('cache_cleared')},
    );
  }

  /// Called when network connectivity is restored
  ///
  /// Clears backoff state and immediately checks if Supabase is reachable.
  /// Returns true if Supabase is now reachable, false otherwise.
  ///
  /// Use this when the device transitions from offline to online to allow
  /// immediate sync retry rather than waiting for the backoff period.
  Future<bool> onNetworkRestored() async {
    AppLogger.instance.event(
      LogEvents.syncConnectivityObserved,
      fields: {
        'step': LogValue.token('network_restored'),
        'failureCount': LogValue.count(_consecutiveFailures),
      },
    );

    // Reset failure count and circuit breaker
    _consecutiveFailures = 0;
    _lastCheckTime = null;
    _resetCircuitBreaker();

    // Immediately check if Supabase is reachable
    return isSupabaseReachable(forceCheck: true);
  }

  /// Reset circuit breaker state
  void _resetCircuitBreaker() {
    if (_circuitBreakerTripped) {
      AppLogger.instance.event(
        LogEvents.syncConnectivityObserved,
        fields: {'step': LogValue.token('circuit_breaker_reset')},
      );
      _healthMonitor.recordCircuitBreakerReset();
    }
    _circuitBreakerTripped = false;
    _circuitBreakerTrippedAt = null;
  }

  /// Get the estimated time until next retry (in seconds)
  ///
  /// Returns 0 if not in backoff, otherwise the remaining backoff time.
  int getSecondsUntilRetry() {
    if (_consecutiveFailures == 0 || _lastCheckTime == null) return 0;
    final backoffSeconds = _calculateBackoffWithJitter();
    final elapsed = DateTime.now().difference(_lastCheckTime!).inSeconds;
    return (backoffSeconds - elapsed).clamp(0, backoffSeconds);
  }
}

/// Provider for Supabase connectivity service
final supabaseConnectivityProvider = Provider<SupabaseConnectivityService>(
  (ref) => SupabaseConnectivityService(
    batteryService: ref.watch(batteryServiceProvider),
    healthMonitor: ref.watch(syncHealthMonitorProvider),
  ),
);

/// Provider that checks if Supabase is reachable
///
/// This is a future provider that performs the actual check.
/// Use this before sync operations to avoid auth token refresh floods.
final isSupabaseReachableProvider = FutureProvider<bool>((ref) async {
  final service = ref.watch(supabaseConnectivityProvider);
  return service.isSupabaseReachable();
});
