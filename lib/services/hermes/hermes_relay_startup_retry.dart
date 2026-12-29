part of 'hermes_relay_providers.dart';

// Throttled startup keeps doubling past the schedule's tail up to this cap
// when the relay sends no Retry-After of its own.
const _hermesRelayStartupThrottleCap = Duration(minutes: 5);

/// Startup retry state for one account, retained across provider rebuilds
/// so rebuilding cannot restart the backoff schedule or repeat quota failures.
final class _HermesRelayStartupRetry {
  final HermesFailureStreak _streak = HermesFailureStreak(now: DateTime.now);
  int _attempt = 0;
  DateTime? _throttledUntil;
  HermesRelayTransportException? _quotaHold;

  /// The count quota that stopped startup. A rebuild repeats it without a
  /// relay call until the app resumes or the account changes.
  HermesRelayTransportException? get quotaHold => _quotaHold;

  /// What is left of a relay throttle; a rebuild must not shortcut it.
  Duration get throttleRemaining {
    final until = _throttledUntil;
    if (until == null) return Duration.zero;
    final remaining = until.difference(DateTime.now());
    return remaining.isNegative ? Duration.zero : remaining;
  }

  void holdQuota(HermesRelayTransportException error) {
    _quotaHold = error;
    AppLogger.instance.event(
      LogEvents.syncHermesSessionFailed,
      fields: {
        ...asyncFailureFields(
          error,
          source: 'hermes_relay_providers',
          operation: 'startup_quota',
          category: 'sync',
        ),
        'attempt': LogValue.count(_attempt + 1),
        'willRetry': LogValue.flag(false),
      },
    );
  }

  /// Clears a quota hold; true when one was held.
  bool releaseQuotaHold() {
    if (_quotaHold == null) return false;
    _quotaHold = null;
    return true;
  }

  /// Next delay for a retryable [error]; logs the first failure of a streak
  /// and a bounded summary, with or without a Retry-After.
  Duration scheduleRetry(Object error, List<Duration> schedule) {
    final retryAfter = error is HermesRelayTransportException
        ? error.retryAfter
        : null;
    final throttled =
        classifyHermesRelayFailure(error) == HermesRelayFailureClass.throttled;
    final attempt = _attempt++;
    final delay = hermesRelayBackoffDelay(
      schedule: schedule,
      attempt: attempt,
      extended: throttled,
      cap: _hermesRelayStartupThrottleCap,
      retryAfter: retryAfter,
      jitter: true,
    );
    _throttledUntil = throttled ? DateTime.now().add(delay) : null;
    final decision = _streak.recordFailure();
    if (decision != HermesFailureStreakLog.suppressed) {
      AppLogger.instance.event(
        LogEvents.syncHermesSessionDegraded,
        fields: {
          ...asyncFailureFields(
            error,
            source: 'hermes_relay_providers',
            operation: 'startup_retry',
            category: 'sync',
          ),
          if (retryAfter != null) 'retryAfterMs': LogValue.elapsed(retryAfter),
          'retryDelayMs': LogValue.elapsed(delay),
          'attempt': LogValue.count(attempt + 1),
          'failureCount': LogValue.count(_streak.failureCount),
          if (decision == HermesFailureStreakLog.summary)
            'suppressedCount': LogValue.count(_streak.takeSuppressed()),
          'downMs': LogValue.elapsed(_streak.downFor),
        },
      );
    }
    return delay;
  }

  void recordStarted() {
    _attempt = 0;
    _throttledUntil = null;
    _quotaHold = null;
    _streak.recordSuccess();
  }
}

bool _isRetryableRelayStartupError(Object error) {
  if (error is! HermesRelayTransportException) return false;
  if (error.isCountQuota) return false;
  return switch (error.failure) {
    HermesRelayTransportFailure.timedOut ||
    HermesRelayTransportFailure.networkUnavailable => true,
    HermesRelayTransportFailure.remoteRejected => switch (error.statusCode) {
      408 || 425 || 429 => true,
      final status? when status >= 500 && status <= 599 => true,
      _ => false,
    },
    HermesRelayTransportFailure.unauthenticated => true,
  };
}

final class _HermesRelayStartupLifetime {
  final Completer<void> _disposed = Completer<void>();

  bool get isDisposed => _disposed.isCompleted;

  void dispose() {
    if (!_disposed.isCompleted) _disposed.complete();
  }

  Future<bool> wait(
    Duration delay,
    Future<void> Function(Duration delay) sleep,
  ) async {
    if (isDisposed) return false;
    await Future.any<void>([sleep(delay), _disposed.future]);
    return !isDisposed;
  }
}
