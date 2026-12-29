// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show HttpException, SocketException;
import 'dart:math' show Random;

import 'package:dio/dio.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'hermes_relay_client.dart';
import 'hermes_relay_media.dart';

/// Schedules one delayed callback. Injected so backoff is testable without a
/// real clock.
typedef HermesRelayTimerFactory =
    Timer Function(Duration delay, void Function() callback);

final Random _reconnectJitterRandom = Random();

Timer hermesRelayRealTimer(Duration delay, void Function() callback) =>
    Timer(delay, callback);

/// How a failed relay call bears on retry policy.
enum HermesRelayFailureClass {
  /// The request never produced an HTTP response: the device or the path to
  /// the relay is down. Retrying immediately cannot help.
  reachability,

  /// The relay answered but asked the client to slow down (429/503).
  throttled,

  /// Anything else: a protocol, authorization or state failure whose retry
  /// policy stays with the caller.
  other,
}

HermesRelayFailureClass classifyHermesRelayFailure(Object error) {
  if (error is HermesRelayTransportException) {
    final status = error.statusCode;
    if (status == 429 || status == 503) {
      return HermesRelayFailureClass.throttled;
    }
    if (status == null &&
        (error.failure == HermesRelayTransportFailure.networkUnavailable ||
            error.failure == HermesRelayTransportFailure.timedOut)) {
      return HermesRelayFailureClass.reachability;
    }
    return HermesRelayFailureClass.other;
  }
  if (error is HermesRelayMediaHttpFailure) {
    final status = error.statusCode;
    return status == 429 || status == 503
        ? HermesRelayFailureClass.throttled
        : HermesRelayFailureClass.other;
  }
  if (error is DioException) {
    final status = error.response?.statusCode;
    if (status == 429 || status == 503) {
      return HermesRelayFailureClass.throttled;
    }
    return isHermesRelayUnreachableDioFailure(error)
        ? HermesRelayFailureClass.reachability
        : HermesRelayFailureClass.other;
  }
  if (error is SocketException || error is TimeoutException) {
    return HermesRelayFailureClass.reachability;
  }
  return HermesRelayFailureClass.other;
}

/// True when Dio never received an HTTP response for the request.
bool isHermesRelayUnreachableDioFailure(DioException error) {
  if (error.response != null) return false;
  return switch (error.type) {
    DioExceptionType.connectionError ||
    DioExceptionType.connectionTimeout ||
    DioExceptionType.sendTimeout ||
    DioExceptionType.receiveTimeout => true,
    DioExceptionType.unknown =>
      error.error is SocketException || error.error is HttpException,
    _ => false,
  };
}

/// Delay before retry [attempt] (zero-based).
///
/// Follows [schedule] and then holds its last entry. When [extended] is set —
/// the relay is unreachable or throttling — the delay keeps doubling past the
/// schedule up to [cap], so a sustained outage settles at one attempt per
/// [cap] instead of one per schedule tail. A configured delay is never
/// shortened by the cap, and a server Retry-After is a floor.
Duration hermesRelayBackoffDelay({
  required List<Duration> schedule,
  required int attempt,
  required bool extended,
  required Duration cap,
  Duration? retryAfter,
  bool jitter = false,
  Random? random,
}) {
  if (schedule.isEmpty) throw ArgumentError.value(schedule, 'schedule');
  final index = attempt < 0 ? 0 : attempt;
  var delay = index < schedule.length
      ? schedule[index]
      : schedule[schedule.length - 1];
  final last = schedule[schedule.length - 1];
  if (extended && index >= schedule.length - 1 && last > Duration.zero) {
    var doubled = last;
    for (var step = schedule.length - 1; step < index; step++) {
      if (doubled >= cap) break;
      doubled *= 2;
    }
    final capped = doubled > cap ? cap : doubled;
    delay = capped > last ? capped : last;
  }
  if (jitter && delay > Duration.zero) {
    // Shorten by at most a quarter so the existing cap remains a ceiling.
    final spread = delay.inMicroseconds ~/ 4;
    if (spread > 0) {
      delay -= Duration(
        microseconds: ((random ?? _reconnectJitterRandom).nextDouble() * spread)
            .floor(),
      );
    }
  }
  if (retryAfter != null && retryAfter > delay) delay = retryAfter;
  return delay;
}

/// What a repeating failure should put in the log.
enum HermesFailureStreakLog {
  /// First failure after health: report it.
  first,

  /// Periodic bounded summary of the failures suppressed since.
  summary,

  /// Counted, not logged.
  suppressed,
}

/// Recovery facts for a streak that just ended.
typedef HermesFailureStreakRecovery = ({int failureCount, Duration downFor});

/// Collapses a sustained failure into transitions plus a bounded summary.
///
/// No timers: the summary is emitted by the next failure after
/// [summaryInterval], so an idle outage costs nothing and the log volume is at
/// most one line per interval regardless of the attempt rate.
final class HermesFailureStreak {
  HermesFailureStreak({
    required DateTime Function() now,
    this.summaryInterval = const Duration(minutes: 5),
  }) : _now = now;

  final DateTime Function() _now;
  final Duration summaryInterval;
  DateTime? _since;
  DateTime? _lastLoggedAt;
  int _failureCount = 0;
  int _suppressedSinceLog = 0;

  bool get active => _since != null;
  int get failureCount => _failureCount;
  int get suppressedSinceLog => _suppressedSinceLog;
  Duration get downFor =>
      _since == null ? Duration.zero : _now().difference(_since!);

  HermesFailureStreakLog recordFailure() {
    final now = _now();
    _failureCount++;
    if (_since == null) {
      _since = now;
      _lastLoggedAt = now;
      _suppressedSinceLog = 0;
      return HermesFailureStreakLog.first;
    }
    if (now.difference(_lastLoggedAt!) >= summaryInterval) {
      _lastLoggedAt = now;
      return HermesFailureStreakLog.summary;
    }
    _suppressedSinceLog++;
    return HermesFailureStreakLog.suppressed;
  }

  /// Consumes the suppressed counter after a summary line reported it.
  int takeSuppressed() {
    final value = _suppressedSinceLog;
    _suppressedSinceLog = 0;
    return value;
  }

  HermesFailureStreakRecovery? recordSuccess() {
    final since = _since;
    if (since == null) return null;
    final recovery = (
      failureCount: _failureCount,
      downFor: _now().difference(since),
    );
    _since = null;
    _lastLoggedAt = null;
    _failureCount = 0;
    _suppressedSinceLog = 0;
    return recovery;
  }
}

/// Replaces one ERROR per failed request with relay reachability transitions.
///
/// Must sit before `ApiLoggingInterceptor` in the Dio chain. A request that
/// never reached the relay (connection refused, no route, connect timeout) is
/// the device or network being offline, not a relay fault; on Android the OS
/// cuts a backgrounded app's network, so every background attempt used to log
/// an ERROR. The first such failure logs a WARNING, later ones are counted
/// into a summary at most once per [HermesFailureStreak.summaryInterval], and
/// the first HTTP response afterwards logs the recovery with the count. Any
/// failure that carried an HTTP response still flows to the normal logger.
final class HermesRelayRequestLogGate extends Interceptor {
  HermesRelayRequestLogGate({
    DateTime Function()? now,
    Duration summaryInterval = const Duration(minutes: 5),
  }) : _streak = HermesFailureStreak(
         now: now ?? DateTime.now,
         summaryInterval: summaryInterval,
       );

  final HermesFailureStreak _streak;

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    _recordReachable();
    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    if (err.response != null) _recordReachable();
    if (!isHermesRelayUnreachableDioFailure(err)) {
      handler.next(err);
      return;
    }
    final decision = _streak.recordFailure();
    if (decision != HermesFailureStreakLog.suppressed) {
      AppLogger.instance.event(
        LogEvents.apiHermesRelayReachabilityDegraded,
        fields: {
          'operation': LogValue.token(
            decision == HermesFailureStreakLog.first
                ? 'unreachable'
                : 'unreachable_summary',
          ),
          'provider': LogValue.token('hermes'),
          'dioType': LogValue.name(err.type),
          'failureCount': LogValue.count(_streak.failureCount),
          if (decision == HermesFailureStreakLog.summary)
            'suppressedCount': LogValue.count(_streak.takeSuppressed()),
          'downMs': LogValue.elapsed(_streak.downFor),
        },
      );
    }
    // Skip the per-request ERROR; the caller still receives the failure.
    handler.reject(err);
  }

  void _recordReachable() {
    final recovery = _streak.recordSuccess();
    if (recovery == null) return;
    AppLogger.instance.event(
      LogEvents.apiHermesRelayReachabilityOk,
      fields: {
        'operation': LogValue.token('reachable'),
        'provider': LogValue.token('hermes'),
        'failureCount': LogValue.count(recovery.failureCount),
        'downMs': LogValue.elapsed(recovery.downFor),
      },
    );
  }
}
