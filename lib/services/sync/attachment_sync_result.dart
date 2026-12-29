// SPDX-License-Identifier: MIT
part of 'attachment_sync_service.dart';

/// Result of an attachment sync operation
class AttachmentSyncResult {
  final bool success;

  /// Transfers remain pending for retry or repair; this is not cycle success.
  final bool degraded;

  /// Waiting for the parent's first acknowledged server write. Not admitted.
  final int heldCount;
  final bool downloadPhaseCompleted;
  final int uploadedCount;
  final int downloadedCount;
  final int failedCount;
  final String? error;

  /// Diagnostic identity must survive the string summary used by existing UI.
  final Object? cause;
  final StackTrace? causeStackTrace;

  AttachmentSyncResult({
    required this.success,
    this.degraded = false,
    this.heldCount = 0,
    this.downloadPhaseCompleted = false,
    this.uploadedCount = 0,
    this.downloadedCount = 0,
    this.failedCount = 0,
    this.error,
    this.cause,
    this.causeStackTrace,
  });

  factory AttachmentSyncResult.success({
    int uploadedCount = 0,
    int downloadedCount = 0,
    int heldCount = 0,
    bool downloadPhaseCompleted = false,
  }) {
    return AttachmentSyncResult(
      success: true,
      heldCount: heldCount,
      downloadPhaseCompleted: downloadPhaseCompleted,
      uploadedCount: uploadedCount,
      downloadedCount: downloadedCount,
    );
  }

  factory AttachmentSyncResult.failure(
    String error, {
    int uploadedCount = 0,
    int downloadedCount = 0,
    int failedCount = 1,
    int heldCount = 0,
    bool downloadPhaseCompleted = false,
    bool degraded = false,
    Object? cause,
    StackTrace? causeStackTrace,
  }) {
    return AttachmentSyncResult(
      success: false,
      heldCount: heldCount,
      downloadPhaseCompleted: downloadPhaseCompleted,
      degraded: degraded,
      uploadedCount: uploadedCount,
      downloadedCount: downloadedCount,
      failedCount: failedCount,
      error: error,
      cause: cause,
      causeStackTrace: causeStackTrace,
    );
  }
}

/// Sanitized terminal class; classification never includes exception text.
enum AttachmentCycleState { skipped, retired, done, held, failed, timedOut }

enum AttachmentCycleFailureReason {
  retired,
  transfer,
  downloadPhaseIncomplete,
  timedOut,
}

bool isAttachmentCycleTimeout(Object? cause) =>
    cause is BoundedRemoteTimeout ||
    (cause is RemoteBlobStoreException && cause.timedOut) ||
    (cause is AttachmentDownloadFailure && cause.timedOut) ||
    (cause != null && asyncFailureIsTimeout(cause));

/// Complete attachment obligation snapshot, including partial work on failure.
final class AttachmentCycleResult {
  const AttachmentCycleResult.skipped() : this(null);

  const AttachmentCycleResult.retired()
    : transfers = null,
      elapsedMs = 0,
      _retired = true;

  const AttachmentCycleResult(this.transfers, {this.elapsedMs = 0})
    : _retired = false;

  final bool _retired;
  final AttachmentSyncResult? transfers;
  final int elapsedMs;
  int get doneCount =>
      (transfers?.uploadedCount ?? 0) + (transfers?.downloadedCount ?? 0);
  int get heldCount => transfers?.heldCount ?? 0;
  int get failedCount => transfers?.failedCount ?? 0;
  bool get downloadPhaseCompleted => transfers?.downloadPhaseCompleted ?? false;

  AttachmentCycleState get state {
    if (_retired) return AttachmentCycleState.retired;
    final result = transfers;
    if (result == null) return AttachmentCycleState.skipped;
    if (!result.success) {
      return isAttachmentCycleTimeout(result.cause)
          ? AttachmentCycleState.timedOut
          : AttachmentCycleState.failed;
    }
    return heldCount > 0
        ? AttachmentCycleState.held
        : AttachmentCycleState.done;
  }

  AttachmentCycleFailureReason? get failureReason => switch (state) {
    AttachmentCycleState.skipped ||
    AttachmentCycleState.done ||
    AttachmentCycleState.held => null,
    AttachmentCycleState.retired => AttachmentCycleFailureReason.retired,
    AttachmentCycleState.timedOut => AttachmentCycleFailureReason.timedOut,
    AttachmentCycleState.failed =>
      downloadPhaseCompleted
          ? AttachmentCycleFailureReason.transfer
          : AttachmentCycleFailureReason.downloadPhaseIncomplete,
  };

  /// Both finalization paths must cross this boundary before publishing OK.
  void requireSuccessful() {
    switch (state) {
      case AttachmentCycleState.skipped:
      case AttachmentCycleState.done:
      case AttachmentCycleState.held:
        return;
      case AttachmentCycleState.retired:
        throw AttachmentSyncOperation.cancelled;
      case AttachmentCycleState.timedOut:
        Error.throwWithStackTrace(
          transfers!.cause!,
          transfers!.causeStackTrace ?? StackTrace.current,
        );
      case AttachmentCycleState.failed:
        final result = transfers!;
        final cause = result.cause;
        if (cause != null) {
          Error.throwWithStackTrace(
            AttachmentSyncFailure('Attachment cycle incomplete', cause: cause),
            result.causeStackTrace ?? StackTrace.current,
          );
        }
        throw StateError('Attachment cycle incomplete');
    }
  }
}

/// Retains the existing phase-failure control flow while carrying diagnostic
/// evidence. A transport cause must not silently change scheduling/status policy.
final class AttachmentSyncFailure extends StateError with LoggableError {
  AttachmentSyncFailure(super.message, {required this.cause});

  final Object cause;

  @override
  String get errorCode => diagnoseFailure(
    cause,
    fallbackCode: unknownDiagnosticErrorCode('sync'),
  ).code;

  @override
  Map<String, LogValue> get fields => failureReasonFields(
    cause,
    fallbackCode: unknownDiagnosticErrorCode('sync'),
  );
}

final class _AttachmentCiphertextPolicyException
    with LoggableError
    implements Exception {
  const _AttachmentCiphertextPolicyException(this.message);

  final String message;

  @override
  String get errorCode => AppErrorCode.attachmentCiphertextPolicyUnclassified;

  @override
  String toString() => message;
}

String? _remoteBlobErrorCode(Object error) {
  return error is LoggableError
      ? error.errorCode
      : AppErrorCode.remoteBlobFailureUnclassified;
}

/// Result of deleting all attachments
class DeleteAllAttachmentsResult {
  final bool success;
  final int deletedCount;
  final String? error;

  DeleteAllAttachmentsResult({
    required this.success,
    this.deletedCount = 0,
    this.error,
  });
}

/// Represents an orphaned attachment (parent message deleted)
class OrphanedAttachment {
  final String syncId;
  final String? storagePath;
  final String? messageSyncId;
  final int revision;

  OrphanedAttachment({
    required this.syncId,
    required this.revision,
    this.storagePath,
    this.messageSyncId,
  });
}

/// Result of orphan cleanup operation
class OrphanCleanupResult {
  final bool success;
  final int cleanedCount;
  final int foundCount;
  final String? error;

  OrphanCleanupResult({
    required this.success,
    this.cleanedCount = 0,
    this.foundCount = 0,
    this.error,
  });
}

/// Preserve unknown outcomes independently of the first confirmed failure.
final class _AttachmentFailureEvidence {
  Object? _first;
  StackTrace? _firstStack;
  Object? _timeout;
  StackTrace? _timeoutStack;

  void retain(Object? error, StackTrace? stack) {
    if (error == null) return;
    _first ??= error;
    _firstStack ??= stack;
    if (_timeout == null && isAttachmentCycleTimeout(error)) {
      _timeout = error;
      _timeoutStack = stack;
    }
  }

  Object? get cause => _timeout ?? _first;
  StackTrace? get stack => _timeout != null ? _timeoutStack : _firstStack;
}
