// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../core/errors/exceptions.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/failure_diagnosis.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

/// Forwards a live action to its UI waiter and reports a late result once.
Future<void> observeHermesPendingMediaAction(
  Completer<void> wait,
  Future<void> Function() action,
  Map<String, LogValue> fields,
) async {
  final clock = Stopwatch()..start();
  Map<String, LogValue> lateFields() => {
    ...fields,
    'phase': LogValue.token('after_ui_wait'),
    'elapsedMs': LogValue.elapsed(clock.elapsed),
  };
  try {
    await action();
  } catch (error, stackTrace) {
    if (!wait.isCompleted) {
      wait.completeError(error, stackTrace);
      return;
    }
    const mediaFailure = LogEvents.storageHermesMediaDegraded;
    final timedOut = failureIsTimedOut(error);
    final event = switch (error) {
      _ when failureIsCancelled(error) =>
        LogEvents.performanceBoundedOperationCancelled,
      _ when timedOut => LogEvents.performanceBoundedOperationTimedOut,
      _ when failureIsUnavailable(error) =>
        LogEvents.performanceBoundedOperationDegraded,
      _ => mediaFailure,
    };
    AppLogger.instance.event(
      event,
      fields: {
        ...lateFields(),
        ...failureReasonFields(
          error,
          fallbackCode: AppErrorCode.boundedOperationFailed,
        ),
        'timedOut': LogValue.flag(timedOut),
        if (!identical(event, mediaFailure))
          'boundedEvent': LogValue.token(mediaFailure.id.replaceAll('.', '_')),
      },
      error: error,
      stackTrace: stackTrace,
    );
    return;
  }
  if (!wait.isCompleted) {
    wait.complete();
    return;
  }
  AppLogger.instance.event(
    LogEvents.uiHermesChatActionOk,
    fields: lateFields(),
  );
}
