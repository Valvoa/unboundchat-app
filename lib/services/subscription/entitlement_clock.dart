// SPDX-License-Identifier: MIT
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../logging/log_events.dart';
import 'subscription_status.dart';

/// Persisted entitlement clock that cannot be rolled backwards.
///
/// Wall time and fresh server observations may advance the clock. Between
/// observations, monotonic elapsed time advances it even if the device wall
/// clock is frozen or moved backwards. A rollback greater than five minutes is
/// considered implausible and exposed for diagnostics/tests, but even smaller
/// corrections never reduce entitlement time and therefore cannot restore or
/// extend access. When preloaded preferences are available, the trusted
/// high-water mark also survives process restarts.
///
/// The one exception is [observeServerNow]: the server's own current time from
/// a fresh, verified sync response may lower a floor that a wrong device clock
/// once pushed implausibly far ahead.
class MonotonicEntitlementClock {
  MonotonicEntitlementClock({
    required DateTime Function() wallNow,
    Duration Function()? monotonicNow,
    SharedPreferences? preferences,
  }) : _wallNow = wallNow,
       _stopwatch = monotonicNow == null ? (Stopwatch()..start()) : null,
       _providedMonotonicNow = monotonicNow,
       _preferences = preferences {
    final persistedMillis = preferences?.getInt(trustedHighWaterPreferencesKey);
    if (persistedMillis != null) {
      try {
        final persisted = DateTime.fromMillisecondsSinceEpoch(
          persistedMillis,
          isUtc: true,
        );
        _trustedHighWater = persisted;
        _wallHighWater = persisted;
        _persistedHighWaterMillis = persistedMillis;
      } on ArgumentError {
        // Ignore malformed alternate/test-entrypoint state.
      }
    }
  }

  static const Duration implausibleRollbackThreshold = Duration(minutes: 5);
  static const String trustedHighWaterPreferencesKey =
      'entitlement_clock_trusted_high_water_ms';

  final DateTime Function() _wallNow;
  final Stopwatch? _stopwatch;
  final Duration Function()? _providedMonotonicNow;
  final SharedPreferences? _preferences;

  DateTime? _trustedNow;
  DateTime? _trustedHighWater;
  DateTime? _wallHighWater;
  Duration? _lastMonotonic;
  int? _persistedHighWaterMillis;
  bool _implausibleRollbackObserved = false;

  bool get implausibleRollbackObserved => _implausibleRollbackObserved;

  Duration _monotonicNow() =>
      _providedMonotonicNow?.call() ?? _stopwatch!.elapsed;

  DateTime now({DateTime? serverAnchor}) {
    final wall = _wallNow().toUtc();
    final monotonic = _monotonicNow();
    final previousTrusted = _trustedNow;
    final previousMonotonic = _lastMonotonic;

    var candidate = wall;
    if (previousTrusted != null && previousMonotonic != null) {
      final rawElapsed = monotonic - previousMonotonic;
      final elapsed = rawElapsed.isNegative ? Duration.zero : rawElapsed;
      final monotonicCandidate = previousTrusted.add(elapsed);
      if (monotonicCandidate.isAfter(candidate)) {
        candidate = monotonicCandidate;
      }
    }

    final trustedHighWater = _trustedHighWater;
    if (trustedHighWater != null && trustedHighWater.isAfter(candidate)) {
      candidate = trustedHighWater;
    }

    final highWater = _wallHighWater;
    if (highWater != null &&
        wall.isBefore(highWater.subtract(implausibleRollbackThreshold))) {
      _implausibleRollbackObserved = true;
    }

    final trustedServerAnchor = serverAnchor?.toUtc();
    if (trustedServerAnchor != null && trustedServerAnchor.isAfter(candidate)) {
      candidate = trustedServerAnchor;
    }

    if (highWater == null || wall.isAfter(highWater)) {
      _wallHighWater = wall;
    }
    if (trustedHighWater == null || candidate.isAfter(trustedHighWater)) {
      _trustedHighWater = candidate;
      _persistHighWater(candidate);
    }
    _trustedNow = candidate;
    _lastMonotonic = monotonic;
    return candidate;
  }

  /// Lowers a trusted floor that is implausibly far ahead of the server's time.
  ///
  /// [serverNow] is the server's current time from a fresh, verified
  /// `sync-subscription` success and [sinceResponse] the time elapsed since
  /// that response arrived; no other source may call this. A floor that is not
  /// more than [implausibleRollbackThreshold] ahead of that time is left
  /// alone, so this never raises the clock and ignores small skew.
  void observeServerNow(DateTime serverNow, Duration sinceResponse) {
    final floor = _trustedHighWater ?? _trustedNow;
    final observed = serverNow.toUtc().add(sinceResponse);
    if (floor == null ||
        !floor.isAfter(observed.add(implausibleRollbackThreshold))) {
      return;
    }
    _trustedHighWater = observed;
    _trustedNow = observed;
    _wallHighWater = observed;
    _lastMonotonic = _monotonicNow();
    _persistHighWater(observed);
  }

  void _persistHighWater(DateTime highWater) {
    final highWaterMillis = highWater.millisecondsSinceEpoch;
    if (_persistedHighWaterMillis == highWaterMillis) return;
    _persistedHighWaterMillis = highWaterMillis;
    final preferences = _preferences;
    if (preferences == null) return;
    runDetachedAction(
      event: LogEvents.subscriptionEntitlementClockPersistDegraded,
      within: InteractionBudgets.storage,
      action: () async {
        await preferences.setInt(
          trustedHighWaterPreferencesKey,
          highWaterMillis,
        );
      },
    );
  }
}

/// Pure entitlement boundary calculation used by Riverpod timers and tests.
class EntitlementBoundaryCalculator {
  EntitlementBoundaryCalculator._();

  static DateTime? nextBoundary({
    required DateTime now,
    SubscriptionStatus? status,
    DateTime? debugProExpiresAt,
  }) {
    final candidates = <DateTime>[
      ?debugProExpiresAt,
      if (status?.expiresAt != null) ...[
        status!.expiresAt!,
        status.expiresAt!.add(
          const Duration(days: SubscriptionStatus.generalGracePeriodDays),
        ),
        status.expiresAt!.add(
          const Duration(days: SubscriptionStatus.syncGracePeriodDays),
        ),
      ],
      if (status?.trialExpiresAt != null) status!.trialExpiresAt!,
      if (status?.promoAccessExpiresAt != null) ...[
        status!.promoAccessExpiresAt!,
        status.promoAccessExpiresAt!.add(
          const Duration(days: SubscriptionStatus.generalGracePeriodDays),
        ),
        status.promoAccessExpiresAt!.add(
          const Duration(days: SubscriptionStatus.syncGracePeriodDays),
        ),
      ],
    ];

    final futureCandidates =
        candidates.where((candidate) => candidate.isAfter(now)).toList()
          ..sort();

    return futureCandidates.isEmpty ? null : futureCandidates.first;
  }
}
