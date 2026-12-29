// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/errors/exceptions.dart';
import 'app_logger.dart';
import 'log_events.dart';
import 'log_fields.dart';

/// Names the exact failing graph boundary without exporting exception text.
/// [provider] must be a source literal, never an account value or user input.
Future<T> traceProviderRebuild<T>({
  required String provider,
  required FutureOr<T> Function() action,
}) async {
  final elapsed = Stopwatch()..start();
  final sink = AppLogger.instance;
  sink.event(
    LogEvents.recoveryProviderRebuildStarted,
    fields: {'provider': LogValue.token(provider)},
    releaseVisible: true,
  );
  try {
    final result = await action();
    sink.event(
      LogEvents.recoveryProviderRebuildOk,
      fields: {
        'provider': LogValue.token(provider),
        'elapsedMs': LogValue.elapsed(elapsed.elapsed),
      },
      releaseVisible: true,
    );
    return result;
  } catch (error) {
    sink.event(
      asyncFailureIsTimeout(error)
          ? LogEvents.recoveryProviderRebuildTimedOut
          : LogEvents.recoveryProviderRebuildFailed,
      fields: {
        'provider': LogValue.token(provider),
        'elapsedMs': LogValue.elapsed(elapsed.elapsed),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          error is LoggableError
              ? error.errorCode
              : asyncFailureIsTimeout(error)
              ? AppErrorCode.localDataProviderRebuildTimedOut
              : AppErrorCode.localDataProviderRebuildFailed,
        ),
      },
      releaseVisible: true,
    );
    rethrow;
  }
}

/// Runs one recovery stage with release-visible start, heartbeat, completion,
/// and failure metadata. It never logs user-controlled content.
Future<T> traceRecoveryStage<T>({
  required RecoveryDiagnosticOperation operation,
  required String stage,
  required Stopwatch totalElapsed,
  required Future<T> Function() action,
  int? count,
  Duration heartbeatInterval = const Duration(seconds: 10),
  AppLogger? logger,
}) async {
  final sink = logger ?? AppLogger.instance;
  sink.event(
    recoveryCheckpoint(operation, RecoveryDiagnosticStatus.started),
    fields: recoveryCheckpointFields(
      operation: operation,
      stage: stage,
      status: RecoveryDiagnosticStatus.started,
      elapsed: totalElapsed.elapsed,
      count: count,
    ),
    releaseVisible: true,
  );
  final heartbeat = Timer.periodic(heartbeatInterval, (_) {
    sink.event(
      recoveryCheckpoint(operation, RecoveryDiagnosticStatus.heartbeat),
      fields: recoveryCheckpointFields(
        operation: operation,
        stage: stage,
        status: RecoveryDiagnosticStatus.heartbeat,
        elapsed: totalElapsed.elapsed,
        count: count,
      ),
      releaseVisible: true,
    );
  });
  try {
    final result = await action();
    sink.event(
      recoveryCheckpoint(operation, RecoveryDiagnosticStatus.completed),
      fields: recoveryCheckpointFields(
        operation: operation,
        stage: stage,
        status: RecoveryDiagnosticStatus.completed,
        elapsed: totalElapsed.elapsed,
        count: count,
      ),
      releaseVisible: true,
    );
    return result;
  } catch (error) {
    sink.event(
      recoveryCheckpoint(operation, RecoveryDiagnosticStatus.failed),
      fields: recoveryCheckpointFields(
        operation: operation,
        stage: stage,
        status: RecoveryDiagnosticStatus.failed,
        elapsed: totalElapsed.elapsed,
        count: count,
        error: error,
        errorCode: operation == RecoveryDiagnosticOperation.databaseReplacement
            ? (error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.databaseRestoreRecoveryUnavailable)
            : null,
      ),
      releaseVisible: true,
    );
    rethrow;
  } finally {
    heartbeat.cancel();
  }
}
