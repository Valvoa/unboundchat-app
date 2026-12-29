// SPDX-License-Identifier: MIT
import 'dart:math';

/// Produces a normalized retry offset in the inclusive range -1 to 1.
typedef SyncRetryJitter = double Function();

/// Shared clock and stable retry tiers for queue and session admission.
/// Session admission uses a longer base window because every cloud reader
/// otherwise repeats the same account-wide refusal.
class SyncRetrySchedule {
  SyncRetrySchedule({
    DateTime Function()? now,
    SyncRetryJitter? retryJitter,
    this.baseDelay = const Duration(seconds: 5),
    this.maxDelay = const Duration(seconds: 80),
  }) : now = now ?? DateTime.now {
    final jitter = retryJitter ?? () => (Random().nextDouble() * 2) - 1;
    _offsets = List<double>.generate(
      tierCount,
      (_) => jitter().clamp(-1.0, 1.0),
      growable: false,
    );
  }

  static const tierCount = 5;
  final DateTime Function() now;
  final Duration baseDelay;
  final Duration maxDelay;
  late final List<double> _offsets;

  /// Sample once per tier so polling never moves the eligibility threshold.
  Duration delayForAttempt(int attempt) {
    RangeError.checkValidIndex(attempt, _offsets, 'attempt');
    final milliseconds = min(
      baseDelay.inMilliseconds * (1 << attempt),
      maxDelay.inMilliseconds,
    );
    return Duration(
      milliseconds: (milliseconds * (1 + _offsets[attempt] * 0.2)).round(),
    );
  }
}
