// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/exceptions.dart';
import 'app_logger.dart';
import 'log_events.dart';
import 'log_fields.dart';

/// Service to throttle repetitive errors to prevent log flooding
///
/// When the same error occurs repeatedly (e.g., auth refresh failures when
/// offline), this service limits how many times it gets logged to prevent:
/// - Massive log files (one repeated error can fill megabytes)
/// - UI freezes from overwhelming the error handlers
/// - Disk space issues on mobile devices
///
/// Once an error exceeds the per-window limit, it enters "persistent
/// throttle" mode — suppressed across window resets until [reset()] is
/// called (typically on network restore). A periodic summary line is
/// emitted every [_persistentSummarySeconds] so the error isn't invisible.
class ErrorThrottleService {
  ErrorThrottleService({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  /// Create a fresh instance for testing (no shared state)
  factory ErrorThrottleService.forTesting({DateTime Function()? clock}) =>
      ErrorThrottleService(clock: clock);

  final DateTime Function() _clock;

  /// Track error occurrences by error type signature
  final Map<String, _ErrorTracker> _errorTrackers = {};

  /// Maximum errors of the same type to log per time window
  static const _maxErrorsPerWindow = 5;

  /// Time window for error throttling (seconds)
  static const _windowSeconds = 60;

  /// Interval for periodic summary of persistently throttled errors
  static const _persistentSummarySeconds = 300; // 5 minutes

  /// Clean up old trackers periodically
  late DateTime _lastCleanup = _clock();
  static const _cleanupIntervalSeconds = 300; // 5 minutes

  /// Check if an error should be logged or throttled
  ///
  /// Returns true if the error should be logged, false if throttled.
  /// Also returns a message about throttling status.
  ({bool shouldLog, String? throttleMessage, int? count, String? errorCode})
  shouldLogError(Object error, {String? eventLabel}) {
    _maybeCleanup();

    final classification = _getErrorSignature(error, eventLabel);
    final now = _clock();

    final tracker = _errorTrackers.putIfAbsent(
      classification.signature,
      () => _ErrorTracker(
        classification.signature,
        classification.errorCode,
        now,
      ),
    );

    // If persistently throttled, stay suppressed regardless of window
    if (tracker.isPersistentlyThrottled) {
      tracker.count++;
      tracker.lastSeen = now;
      final summary = _maybePersistentSummary(tracker, now);
      return (
        shouldLog: false,
        throttleMessage: summary,
        count: summary == null ? null : tracker.suppressedCount,
        errorCode: summary == null ? null : tracker.errorCode,
      );
    }

    // Reset window if it's expired
    if (now.difference(tracker.windowStart).inSeconds >= _windowSeconds) {
      tracker.resetWindow(now);
    }

    tracker.count++;
    tracker.lastSeen = now;

    if (tracker.count <= _maxErrorsPerWindow) {
      // Log normally
      return (
        shouldLog: true,
        throttleMessage: null,
        count: null,
        errorCode: null,
      );
    } else if (tracker.count == _maxErrorsPerWindow + 1) {
      // First throttled occurrence — enter persistent throttle
      tracker.isPersistentlyThrottled = true;
      tracker.lastSummaryTime = now;
      return (
        shouldLog: false,
        throttleMessage:
            'Error throttled: "${_truncate(classification.signature, 80)}" '
            'occurred '
            '$_maxErrorsPerWindow+ times in ${_windowSeconds}s. '
            'Suppressing until connectivity restores.',
        count: tracker.suppressedCount,
        errorCode: tracker.errorCode,
      );
    } else {
      // Silently throttle
      return (
        shouldLog: false,
        throttleMessage: null,
        count: null,
        errorCode: null,
      );
    }
  }

  /// Emit a periodic summary line for a persistently throttled error.
  /// Returns a message if it's time for a summary, null otherwise.
  String? _maybePersistentSummary(_ErrorTracker tracker, DateTime now) {
    if (tracker.lastSummaryTime == null ||
        now.difference(tracker.lastSummaryTime!).inSeconds >=
            _persistentSummarySeconds) {
      tracker.lastSummaryTime = now;
      final elapsed = now
          .difference(tracker.lastSeen)
          .inSeconds
          .clamp(0, 99999);
      return 'ErrorThrottle: "${_truncate(tracker.signature, 60)}" '
          'still occurring (suppressed: ${tracker.suppressedCount}, '
          'last: ${elapsed}s ago)';
    }
    return null;
  }

  /// Get statistics about throttled errors
  Map<String, int> getThrottledErrorStats() {
    final stats = <String, int>{};
    for (final entry in _errorTrackers.entries) {
      if (entry.value.count > _maxErrorsPerWindow) {
        stats[entry.key] = entry.value.count;
      }
    }
    return stats;
  }

  /// Get total suppressed error count
  int getTotalSuppressedCount() {
    int total = 0;
    for (final tracker in _errorTrackers.values) {
      if (tracker.count > _maxErrorsPerWindow) {
        total += tracker.count - _maxErrorsPerWindow;
      }
    }
    return total;
  }

  /// Log a summary of all throttled errors (call periodically or on app exit)
  void logThrottleSummary() {
    final stats = getThrottledErrorStats();
    if (stats.isEmpty) return;

    final total = getTotalSuppressedCount();
    AppLogger.instance.event(
      LogEvents.performanceErrorThrottleSummaryTrace,
      fields: {
        'suppressedCount': LogValue.count(total),
        'errorTypeCount': LogValue.count(stats.length),
      },
    );

    for (final entry in stats.entries) {
      AppLogger.instance.event(
        LogEvents.performanceErrorThrottleBucketTrace,
        fields: errorThrottleBucketFields(
          signature: entry.key,
          count: entry.value,
        ),
      );
    }
  }

  /// Reset all trackers (call when connectivity is restored)
  void reset() {
    if (_errorTrackers.isNotEmpty) {
      // Log summary before clearing so we know what was suppressed
      final persistentCount = _errorTrackers.values
          .where((t) => t.isPersistentlyThrottled)
          .length;
      if (persistentCount > 0) {
        logThrottleSummary();
      }
    }
    final trackerCount = _errorTrackers.length;
    _errorTrackers.clear();
    AppLogger.instance.event(
      LogEvents.performanceErrorThrottleResetTrace,
      fields: {'trackerCount': LogValue.count(trackerCount)},
    );
  }

  /// Clean up old trackers to prevent memory leaks
  void _maybeCleanup() {
    final now = _clock();
    if (now.difference(_lastCleanup).inSeconds < _cleanupIntervalSeconds) {
      return;
    }

    _lastCleanup = now;
    final keysToRemove = <String>[];

    for (final entry in _errorTrackers.entries) {
      // Don't clean up persistently throttled trackers — they stay
      // until reset() is called
      if (entry.value.isPersistentlyThrottled) continue;

      // Remove trackers not seen in the last 5 minutes
      if (now.difference(entry.value.lastSeen).inSeconds >
          _cleanupIntervalSeconds) {
        keysToRemove.add(entry.key);
      }
    }

    for (final key in keysToRemove) {
      _errorTrackers.remove(key);
    }

    if (keysToRemove.isNotEmpty) {
      AppLogger.instance.event(
        LogEvents.performanceErrorThrottleCleanupTrace,
        fields: {'trackerCount': LogValue.count(keysToRemove.length)},
      );
    }
  }

  /// Generate a content-free signature for grouping and diagnostics.
  ///
  /// Exception strings are inspected only to assign a finite category; they
  /// are never retained, returned, or logged because they can embed prompts,
  /// OAuth URLs, response bodies, and local paths.
  ({String signature, String errorCode}) _getErrorSignature(
    Object error,
    String? eventLabel,
  ) {
    final errorText = error.toString().toLowerCase();
    final fallbackCode = switch (errorText) {
      final value when value.contains('authretryablefetch') => 'auth_network',
      final value
          when value.contains('socket') ||
              value.contains('network') ||
              value.contains('connection') =>
        'network',
      final value when value.contains('timeout') => 'timeout',
      final value when value.contains('rate limit') || value.contains('429') =>
        'rate_limit',
      _ => 'other',
    };
    final declaredErrorCode = error is LoggableError ? error.errorCode : null;
    final errorCode =
        declaredErrorCode != null &&
            RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(declaredErrorCode)
        ? declaredErrorCode
        : fallbackCode;
    final context =
        eventLabel != null &&
            RegExp(r'^[a-z][a-z0-9_]{0,63}$').hasMatch(eventLabel)
        ? eventLabel
        : 'error';
    return (signature: '$context:$errorCode', errorCode: errorCode);
  }

  String _truncate(String s, int maxLen) {
    if (s.length <= maxLen) return s;
    return '${s.substring(0, maxLen)}...';
  }
}

/// Internal tracker for a specific error type
class _ErrorTracker {
  final String signature;
  final String errorCode;
  int count = 0;
  late DateTime windowStart;
  late DateTime lastSeen;

  /// Once true, this error stays suppressed across window resets
  /// until ErrorThrottleService.reset() clears all trackers.
  bool isPersistentlyThrottled = false;

  /// Last time a periodic summary was emitted for this tracker
  DateTime? lastSummaryTime;

  _ErrorTracker(this.signature, this.errorCode, DateTime now)
    : windowStart = now,
      lastSeen = now;

  int get suppressedCount =>
      (count - ErrorThrottleService._maxErrorsPerWindow).clamp(0, count);

  /// Reset the window counter (but NOT persistent throttle state)
  void resetWindow(DateTime now) {
    count = 0;
    windowStart = now;
  }
}

/// Provider for [ErrorThrottleService]. Process-wide single instance per
/// Riverpod container — call sites in main.dart's error handlers cache
/// a local ref, and sync_scheduler reads via its own `_ref`.
final errorThrottleServiceProvider = Provider<ErrorThrottleService>((ref) {
  return ErrorThrottleService();
});
