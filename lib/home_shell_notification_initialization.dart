// SPDX-License-Identifier: MIT
import 'core/errors/exceptions.dart';
import 'services/logging/app_logger.dart';
import 'services/logging/failure_diagnosis.dart';
import 'services/logging/log_events.dart';
import 'services/logging/log_fields.dart';

/// Owns the content-free startup outcome for run notifications.
Future<void> initializeHomeShellAgentNotifications(
  Future<void> Function() initialize, {
  required bool Function() isCurrent,
}) async {
  final watch = Stopwatch()..start();
  final operationId = identityHashCode(watch);
  AppLogger.instance.event(
    LogEvents.agentRunNotificationInitializationStarted,
    fields: {
      'operationId': LogValue.count(operationId),
      'operation': LogValue.token('initialize'),
      'entityKind': LogValue.token('run_notification'),
    },
  );
  try {
    await initialize();
    AppLogger.instance.event(
      isCurrent()
          ? LogEvents.agentRunNotificationInitializationOk
          : LogEvents.agentRunNotificationInitializationCancelled,
      fields: {
        'operationId': LogValue.count(operationId),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
      },
    );
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      failureIsTimedOut(error)
          ? LogEvents.agentRunNotificationInitializationTimedOut
          : failureIsCancelled(error)
          ? LogEvents.agentRunNotificationInitializationCancelled
          : failureIsUnavailable(error)
          ? LogEvents.agentRunNotificationInitializationDegraded
          : LogEvents.agentRunNotificationInitializationFailed,
      fields: {
        ...failureReasonFields(
          error,
          fallbackCode: AppErrorCode.agentNotificationInitializationFailed,
        ),
        'operationId': LogValue.count(operationId),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
        'operation': LogValue.token('initialize'),
        'entityKind': LogValue.token('run_notification'),
      },
      error: error,
      stackTrace: stackTrace,
    );
  }
}
