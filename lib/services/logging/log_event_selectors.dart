// SPDX-License-Identifier: MIT
import 'app_logger.dart';
import '../../core/errors/exceptions.dart';
import 'failure_diagnosis.dart';
import 'log_event.dart';
import 'log_events.dart';

/// Enum-to-event selector helpers moved out of the LogEvents facade so the
/// facade stays a pure alias index (its large-file exemption depends on it).
LogEvent recoveryCheckpoint(
  RecoveryDiagnosticOperation operation,
  RecoveryDiagnosticStatus status,
) {
  return switch ((operation, status)) {
    (
      RecoveryDiagnosticOperation.legacyGuestImport,
      RecoveryDiagnosticStatus.started,
    ) =>
      LogEvents.recoveryLegacyGuestImportStarted,
    (
      RecoveryDiagnosticOperation.legacyGuestImport,
      RecoveryDiagnosticStatus.heartbeat,
    ) =>
      LogEvents.recoveryLegacyGuestImportProgress,
    (
      RecoveryDiagnosticOperation.legacyGuestImport,
      RecoveryDiagnosticStatus.completed,
    ) =>
      LogEvents.recoveryLegacyGuestImportOk,
    (
      RecoveryDiagnosticOperation.legacyGuestImport,
      RecoveryDiagnosticStatus.failed,
    ) =>
      LogEvents.recoveryLegacyGuestImportFailed,
    (
      RecoveryDiagnosticOperation.legacyGuestImport,
      RecoveryDiagnosticStatus.observed,
    ) =>
      LogEvents.recoveryLegacyGuestImportObserved,
    (
      RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
      RecoveryDiagnosticStatus.started,
    ) =>
      LogEvents.recoveryLegacyGuestSyncConfirmationStarted,
    (
      RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
      RecoveryDiagnosticStatus.heartbeat,
    ) =>
      LogEvents.recoveryLegacyGuestSyncConfirmationProgress,
    (
      RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
      RecoveryDiagnosticStatus.completed,
    ) =>
      LogEvents.recoveryLegacyGuestSyncConfirmationOk,
    (
      RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
      RecoveryDiagnosticStatus.failed,
    ) =>
      LogEvents.recoveryLegacyGuestSyncConfirmationFailed,
    (
      RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
      RecoveryDiagnosticStatus.observed,
    ) =>
      LogEvents.recoveryLegacyGuestSyncConfirmationObserved,
    (
      RecoveryDiagnosticOperation.databaseReplacement,
      RecoveryDiagnosticStatus.started,
    ) =>
      LogEvents.recoveryDatabaseReplacementStarted,
    (
      RecoveryDiagnosticOperation.databaseReplacement,
      RecoveryDiagnosticStatus.heartbeat,
    ) =>
      LogEvents.recoveryDatabaseReplacementProgress,
    (
      RecoveryDiagnosticOperation.databaseReplacement,
      RecoveryDiagnosticStatus.completed,
    ) =>
      LogEvents.recoveryDatabaseReplacementOk,
    (
      RecoveryDiagnosticOperation.databaseReplacement,
      RecoveryDiagnosticStatus.failed,
    ) =>
      LogEvents.recoveryDatabaseReplacementFailed,
    (
      RecoveryDiagnosticOperation.databaseReplacement,
      RecoveryDiagnosticStatus.observed,
    ) =>
      LogEvents.recoveryDatabaseReplacementObserved,
  };
}

LogEvent syncAttachmentCheckpoint(SyncDiagnosticStatus status) {
  return switch (status) {
    SyncDiagnosticStatus.started => LogEvents.syncAttachmentSyncStarted,
    SyncDiagnosticStatus.completed => LogEvents.syncAttachmentSyncOk,
    SyncDiagnosticStatus.failed => LogEvents.syncAttachmentSyncFailed,
    SyncDiagnosticStatus.observed => LogEvents.syncAttachmentSyncObserved,
  };
}

/// Refusal and deliberate retirement are expected terminal outcomes. A real
/// preparation, persistence or cleanup defect retains error severity.
LogEvent agentOrchestratorFailureEvent(Object error) {
  if (failureIsCancelled(error)) return LogEvents.agentOrchestratorRunCancelled;
  if (failureIsTimedOut(error)) return LogEvents.agentOrchestratorRunTimedOut;
  if (error is LoggableError &&
      {
        AppErrorCode.aiTransferPermissionRequired,
        AppErrorCode.aiTransferContextChanged,
        AppErrorCode.aiTransferRetentionUnavailable,
        AppErrorCode.localDataWorkAdmissionBlocked,
      }.contains(error.errorCode)) {
    return LogEvents.agentOrchestratorRunBlocked;
  }
  return LogEvents.agentOrchestratorRunFailed;
}

/// Deadlines leave send acceptance unknown and must retain warning severity.
LogEvent chatSendFailureEvent(Object error) => failureIsTimedOut(error)
    ? LogEvents.chatApiRequestTimedOut
    : LogEvents.chatSendMessageFailed;
