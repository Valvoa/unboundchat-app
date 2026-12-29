// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/isolate.dart' show DriftRemoteException;
import 'package:dio/dio.dart' show DioException, DioExceptionType;
import 'package:path_provider/path_provider.dart'
    show MissingPlatformDirectoryException;
import 'package:sqlite3/sqlite3.dart' show SqliteException;
import 'package:timezone/timezone.dart'
    show LocationNotFoundException, TimeZoneInitException;

import 'package:flutter_riverpod/misc.dart' show ProviderException;
import 'package:flutter/services.dart'
    show PlatformException, MissingPluginException;

import '../../../../core/errors/exceptions.dart';
import '../../../../core/storage/owned_file_lock.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../logging/log_event.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_fields.dart';
import '../../../logging/log_events.dart';
import '../../../logging/failure_diagnosis.dart';
import '../../agent_run_lifecycle.dart';
import '../../code/agent_code_sandbox.dart' show CodeNativeCleanupDebt;

/// Retains the startup stage without exposing an SDK message or user data.
final class ScheduleOperationFailure with LoggableError implements Exception {
  const ScheduleOperationFailure(this.cause, {required this.phase});
  final Object cause;
  final String phase;

  @override
  String get errorCode => scheduleErrorCode(cause);
}

/// Riverpod can wrap the original refusal more than once during graph reads.
Object scheduleUnderlyingError(Object error) {
  while (true) {
    switch (error) {
      case ProviderException(:final exception):
        error = exception;
      case DriftRemoteException(:final remoteCause):
        error = remoteCause;
      case ScheduleOperationFailure(:final cause):
        error = cause;
      // Only cause-carrying transport failures are wrappers. A receive
      // deadline stays unknown even if Dio also retained a native cause.
      case DioException(:final type, error: final Object cause)
          when type == DioExceptionType.connectionError ||
              type == DioExceptionType.unknown:
        error = cause;
      default:
        return error;
    }
  }
}

/// Uses declared codes even when the shipped build renames exception types.
String scheduleErrorCode(Object error) {
  final cause = scheduleUnderlyingError(error);
  if (cause is LoggableError) return cause.errorCode;
  if (cause is TimeoutException) return AppErrorCode.agentCronTimedOut;
  if (cause is PlatformException && cause.code == 'schedule_stopped') {
    return AppErrorCode.agentCronWorkerStopped;
  }
  if (cause is CodeNativeCleanupDebt) {
    return AppErrorCode.agentCronNativeCleanupUnproved;
  }
  if (cause is MissingPlatformDirectoryException) {
    return AppErrorCode.agentCronStorageDirectoryUnavailable;
  }
  if (cause is OwnedFileLockCancelled) return AppErrorCode.agentRunCancelled;
  if (cause is OwnedFileLockSettlementUnknown) {
    return AppErrorCode.agentCronFileLockSettlementUnknown;
  }
  if (cause is SqliteException) {
    return switch (cause.resultCode) {
      5 => AppErrorCode.agentCronSqliteBusy,
      6 => AppErrorCode.agentCronSqliteLocked,
      8 => AppErrorCode.agentCronSqliteReadOnly,
      14 => AppErrorCode.agentCronSqliteCannotOpen,
      13 => AppErrorCode.agentCronSqliteFull,
      10 => AppErrorCode.agentCronSqliteIo,
      11 || 26 => AppErrorCode.agentCronSqliteCorrupt,
      19 => AppErrorCode.agentCronSqliteConstraint,
      _ => AppErrorCode.agentCronSqliteFailed,
    };
  }
  if (cause is FileSystemException) {
    return scheduleFileErrorCode(cause, windows: Platform.isWindows);
  }
  if (cause is ProcessException) {
    return AppErrorCode.agentCronProcessLaunchFailed;
  }
  if (cause is LocationNotFoundException) {
    return AppErrorCode.agentCronTimeZoneInvalid;
  }
  if (cause is TimeZoneInitException) {
    return AppErrorCode.agentCronTimeZoneUnavailable;
  }
  if (cause is MissingPluginException) {
    return AppErrorCode.platformPluginMissing;
  }
  if (cause is PlatformException) {
    return switch (cause.code) {
      'schedule_timezone_unavailable' =>
        AppErrorCode.agentCronTimeZoneUnavailable,
      'schedule_timezone_invalid' => AppErrorCode.agentCronTimeZoneInvalid,
      'schedule_timezone_dst_disabled' =>
        AppErrorCode.agentCronTimeZoneDstDisabled,
      _ => AppErrorCode.agentCronPlatformFailed,
    };
  }
  if (cause is TypeError) return AppErrorCode.agentCronTypeError;
  if (cause is UnsupportedError) return AppErrorCode.agentCronUnsupported;
  // Share the transport/format/state taxonomy; never expose native messages.
  return diagnoseFailure(
    cause,
    fallbackCode: AppErrorCode.agentCronFailureUnclassified,
  ).code;
}

/// Windows errors are Win32 codes; POSIX errno uses a different number space.
String scheduleFileErrorCode(
  FileSystemException error, {
  required bool windows,
}) {
  final code = error.osError?.errorCode;
  if (windows) {
    return switch (code) {
      2 || 3 => AppErrorCode.agentCronFileNotFound,
      5 => AppErrorCode.agentCronFileAccessDenied,
      32 || 33 => AppErrorCode.agentCronFileLocked,
      39 || 112 => AppErrorCode.agentCronFileFull,
      _ => AppErrorCode.agentCronFileSystemFailed,
    };
  }
  return switch (code) {
    2 => AppErrorCode.agentCronFileNotFound,
    1 || 13 => AppErrorCode.agentCronFileAccessDenied,
    28 => AppErrorCode.agentCronFileFull,
    _ => AppErrorCode.agentCronFileSystemFailed,
  };
}

/// Explains the typed cause without native text or release runtime names.
String scheduleFailureReason(Object error) {
  final cause = scheduleUnderlyingError(error);
  if (cause is PlatformException && cause.code == 'schedule_stopped') {
    return 'worker_stopped';
  }
  final diagnosis = diagnoseFailure(
    cause,
    fallbackCode: AppErrorCode.agentCronFailureUnclassified,
  );
  final code = scheduleErrorCode(cause);
  if (diagnosis.code == AppErrorCode.agentCronFailureUnclassified &&
      code != AppErrorCode.agentCronFailureUnclassified) {
    return code;
  }
  return diagnosis.reason;
}

/// Marks a stage on the original failure, preserving its stack for local use.
Future<T> schedulePhase<T>(String phase, Future<T> Function() action) async {
  try {
    return await action();
  } catch (error, stack) {
    if (error is ScheduleOperationFailure) rethrow;
    Error.throwWithStackTrace(
      ScheduleOperationFailure(error, phase: phase),
      stack,
    );
  }
}

/// Keeps the innermost stage when several provider layers relay one failure.
String scheduleErrorPhase(Object error, {required String fallback}) {
  var phase = fallback;
  while (true) {
    switch (error) {
      case ProviderException(:final exception):
        error = exception;
      case DriftRemoteException(:final remoteCause):
        error = remoteCause;
      case ScheduleOperationFailure(:final cause, phase: final captured):
        phase = captured;
        error = cause;
      default:
        return phase;
    }
  }
}

/// A refused owner is cancellation; a timeout leaves the effect unknown.
LogEvent scheduleTickErrorEvent(Object error) {
  final cause = scheduleUnderlyingError(error);
  if (cause is LocalDataWorkAdmissionException ||
      cause is AgentRunCancelledException ||
      cause is OwnedFileLockCancelled ||
      cause is PlatformException && cause.code == 'schedule_stopped') {
    return LogEvents.agentRuntimeCronTickCancelled;
  }
  if (failureIsTimedOut(cause)) return LogEvents.agentRuntimeCronTickTimedOut;
  return LogEvents.agentRuntimeCronTickFailed;
}

/// Uses the same refusal taxonomy for a manually launched fire.
LogEvent scheduleFireErrorEvent(Object error) =>
    switch (scheduleTickErrorEvent(error).outcome) {
      LogOutcome.cancelled => LogEvents.agentRuntimeCronFireCancelled,
      LogOutcome.timedOut => LogEvents.agentRuntimeCronFireTimedOut,
      _ => LogEvents.agentRuntimeCronFireFailed,
    };

/// A late scan is evidence of delay, not proof of a particular OS decision.
void logScheduleDeadline({
  required int jobId,
  required String trigger,
  required DateTime dueAt,
  required DateTime firstDueAt,
  required DateTime observedAt,
  int missedCount = 0,
}) {
  final first = firstDueAt.isBefore(dueAt) ? firstDueAt : dueAt;
  final late = observedAt.difference(first);
  if (late <= Duration.zero) return;
  AppLogger.instance.event(
    LogEvents.agentScheduleDeadlineDegraded,
    fields: {
      'jobId': LogValue.count(jobId),
      'missedCount': LogValue.count(missedCount),
      'trigger': LogValue.token(trigger),
      'dueAtMs': LogValue.number(dueAt.millisecondsSinceEpoch),
      'firstDueAtMs': LogValue.number(first.millisecondsSinceEpoch),
      'observedAtMs': LogValue.number(observedAt.millisecondsSinceEpoch),
      'lateByMs': LogValue.elapsed(late),
      'latestDueLateByMs': LogValue.elapsed(observedAt.difference(dueAt)),
      'reason': LogValue.token(
        trigger == 'androidWorker'
            ? 'os_dispatch_time_not_guaranteed'
            : 'late_dispatch_observed',
      ),
      // Android does not provide a historical reason for a delayed dispatch.
      // Keep that unknown explicit; present-day idle flags cannot prove it.
      'errorCode': LogValue.errorCode(
        AppErrorCode.agentCronFailureUnclassified,
      ),
      'errorRuntimeType': LogValue.errorType(null),
    },
  );
}
