// SPDX-License-Identifier: MIT
import 'dart:async';

import '../config/interaction_budgets.dart';
import '../errors/exceptions.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/failure_diagnosis.dart';
import '../../services/logging/log_event.dart';
import '../../services/logging/log_fields.dart';
import '../../services/logging/log_events.dart';

/// Await [future] with a finite deadline.
///
/// A timeout is a typed, logged outcome - never a hang. Rethrows after logging;
/// callers that must not throw use [boundedOr]. Explicit owner retirement via
/// [AsyncOperationCancelledException] logs a cancelled outcome and is rethrown;
/// unrelated failures retain their severity even while an owner is retiring.
/// The cancelled event retains the caller's event id in `boundedEvent`.
///
/// [onTimeout] may be a `timedOut` event or a generic failure event. A
/// `timedOut` event is only emitted for a typed deadline: field
/// triage reads the event id first, so a non-timeout failure under a
/// `timedOut` event is logged as `performance.bounded_operation.failed` with
/// `boundedEvent` naming the caller's event. A generic failure
/// event is replaced by a warning timeout event when its deadline expires.
///
/// [reportError] transfers diagnostic ownership to a domain boundary. It must
/// report every error, including deadlines; the original error is still rethrown.
///
/// [reportedElsewhere] also transfers diagnostic ownership, per error: when it
/// returns true the owner has already reported that error, so no event is
/// emitted here and the original error is rethrown. It is not consulted when
/// [reportError] is set.
Future<T> bounded<T>(
  Future<T> future, {
  required Duration within,
  required LogEvent onTimeout,
  bool localOnly = false,
  LogEvent? onFailure,
  LogEvent? onDegraded,
  String failureCode = AppErrorCode.boundedOperationFailed,
  Map<String, LogValue> fields = const {},
  void Function(Object error, Duration elapsed)? reportError,
  bool Function(Object error)? reportedElsewhere,
}) async {
  final stopwatch = Stopwatch()..start();
  try {
    final value = await future.timeout(within);
    stopwatch.stop();
    return value;
  } catch (error, stackTrace) {
    stopwatch.stop();
    if (reportError != null) {
      reportError(error, stopwatch.elapsed);
      rethrow;
    }
    if (reportedElsewhere != null && reportedElsewhere(error)) rethrow;
    final timedOut = failureIsTimedOut(error);
    // A timeout-named id must never label a failure that was not a timeout.
    // Such an error is logged under the generic bounded
    // failure event, naming the caller's event so the line stays traceable.
    final honestEvent = _boundedOutcome(
      onTimeout,
      error,
      onFailure: onFailure,
      onDegraded: onDegraded,
    );
    AppLogger.instance.event(
      honestEvent,
      localOnly: localOnly,
      fields: {
        ...failureReasonFields(error, fallbackCode: failureCode),
        ...fields,
        if (!identical(honestEvent, onTimeout))
          'boundedEvent': LogValue.token(onTimeout.id.replaceAll('.', '_')),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'timedOut': LogValue.flag(timedOut),
      },
      error: error,
      stackTrace: stackTrace,
    );
    rethrow;
  }
}

/// Fail-closed variant: never throws.
///
/// Returns [fallback] when [future] times out OR fails, and logs the reason
/// either way. The fallback must be the SAFE value - the one that degrades to a
/// visible affordance rather than silently granting something.
Future<T> boundedOr<T>(
  Future<T> future, {
  required T fallback,
  required Duration within,
  required LogEvent onFailure,
  Map<String, LogValue> fields = const {},
}) async {
  final stopwatch = Stopwatch()..start();
  try {
    final value = await future.timeout(within);
    stopwatch.stop();
    return value;
  } catch (error, stackTrace) {
    stopwatch.stop();
    final timedOut = failureIsTimedOut(error);
    // Same honesty rule as [bounded]: a timeout-named id never labels a
    // failure that was not a timeout.
    final honestEvent = _boundedOutcome(onFailure, error);
    AppLogger.instance.event(
      honestEvent,
      fields: {
        ...failureReasonFields(
          error,
          fallbackCode: AppErrorCode.boundedOperationFailed,
        ),
        ...fields,
        if (!identical(honestEvent, onFailure))
          'boundedEvent': LogValue.token(onFailure.id.replaceAll('.', '_')),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'timedOut': LogValue.flag(timedOut),
      },
      error: error,
      stackTrace: stackTrace,
    );
    return fallback;
  }
}

LogEvent _boundedOutcome(
  LogEvent requested,
  Object error, {
  LogEvent? onFailure,
  LogEvent? onDegraded,
}) {
  if (failureIsCancelled(error)) {
    return LogEvents.performanceBoundedOperationCancelled;
  }
  if (failureIsTimedOut(error)) {
    return requested.outcome == LogOutcome.timedOut
        ? requested
        : LogEvents.performanceBoundedOperationTimedOut;
  }
  if (failureIsUnavailable(error)) {
    return onDegraded ?? LogEvents.performanceBoundedOperationDegraded;
  }
  return onFailure ??
      (requested.outcome == LogOutcome.timedOut
          ? LogEvents.performanceBoundedOperationFailed
          : requested);
}

/// Start [action] without awaiting it, but never drop its failure.
///
/// The replacement for `unawaited(f())`: the future runs detached, and any
/// error or timeout is logged as [event] instead of vanishing.
void runDetachedAction({
  required LogEvent event,
  required Future<void> Function() action,
  Duration within = InteractionBudgets.network,
  Map<String, LogValue> fields = const {},
}) {
  unawaited(
    boundedOr<void>(
      Future<void>.sync(action),
      fallback: null,
      within: within,
      onFailure: event,
      fields: fields,
    ).catchError((Object error, StackTrace stackTrace) {
      // `boundedOr` is fail-closed. This last-resort handler ensures a future
      // implementation regression still cannot escape as an unhandled error.
      AppLogger.instance.event(
        event,
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.boundedOperationFailed,
          ),
          ...fields,
        },
        error: error,
        stackTrace: stackTrace,
      );
    }),
  );
}
