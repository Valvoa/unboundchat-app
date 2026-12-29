// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import 'app_logger.dart';
import 'log_event.dart';
import 'log_events.dart';
import 'log_fields.dart';

/// Diagnostic outcomes for one bounded admission wait.
enum HermesDeleteWaitOutcome { ready, timedOut, cancelled, refused }

/// Keeps the Hermes feature kernel independent of the logger implementation.
void recordHermesChatActionEvent(
  LogEvent event, {
  required String operation,
  required int conversationId,
  required Duration elapsed,
  Object? error,
  String? reason,
  Enum? stage,
  Enum? routeCondition,
  Duration? waited,
  HermesDeleteWaitOutcome? waitOutcome,
  String errorCode = AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
}) {
  AppLogger.instance.event(
    event,
    fields: {
      'operation': LogValue.token(operation),
      'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
      'elapsedMs': LogValue.elapsed(elapsed),
      if (reason != null) 'reason': LogValue.token(reason),
      if (stage != null) 'stage': LogValue.name(stage),
      if (routeCondition != null)
        'routeCondition': LogValue.name(routeCondition),
      if (waited != null) 'waitedMs': LogValue.elapsed(waited),
      if (waitOutcome != null) 'waitOutcome': LogValue.name(waitOutcome),
      if (error != null) ...{
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(errorCode),
      },
    },
  );
}

/// Records one failed Hermes Stop request with its request correlation and
/// the [phase] its failure site names: `binding_read`, `flight_deadline` or
/// `leaf`.
void recordHermesLiveStopFailure(
  Object error,
  StackTrace stackTrace, {
  required int operationId,
  required Duration elapsed,
  required String phase,
  Enum? reason,
}) {
  AppLogger.instance.event(
    LogEvents.uiActionFailed,
    fields: {
      'operation': LogValue.token('agent_native_control'),
      'phase': LogValue.token(phase),
      'errorCode': LogValue.errorCode(
        error is TimeoutException
            ? AppErrorCode.operationTimedOut
            : AppErrorCode.agentSelectionUnavailable,
      ),
      'errorRuntimeType': LogValue.errorType(error),
      if (reason != null) 'reason': LogValue.name(reason),
      'operationId': LogValue.count(operationId),
      'durationMs': LogValue.elapsed(elapsed),
    },
    stackTrace: stackTrace,
  );
}
