// SPDX-License-Identifier: MIT
import '../../core/diagnostics/attachment_download_vocabulary.dart';
import '../../core/errors/exceptions.dart';
import '../logging/log_fields.dart';
import 'remote_blob_store.dart';

/// Safe failure identity at the attachment download boundary.
final class AttachmentDownloadFailure with LoggableError implements Exception {
  const AttachmentDownloadFailure(
    this.errorCode, {
    required this.stage,
    this.retriable = false,
    this.httpStatus,
    this.cause,
  });

  /// Wraps an error once, preserving the stage where it first occurred.
  factory AttachmentDownloadFailure.at(Object error, String stage) {
    if (error is AttachmentDownloadFailure) return error;
    if (error is RemoteBlobStoreException) {
      return AttachmentDownloadFailure(
        error.errorCode,
        stage: stage,
        retriable: error.isRetriable,
        httpStatus: error.httpStatus,
        cause: error,
      );
    }
    return AttachmentDownloadFailure(
      error is LoggableError
          ? error.errorCode
          : switch (stage) {
              'decrypt' => AppErrorCode.attachmentDecryptFailed,
              'verify' => AppErrorCode.attachmentMetadataInvalid,
              'write' => AppErrorCode.attachmentWriteFailed,
              'db' => AppErrorCode.attachmentDatabaseFailed,
              _ => AppErrorCode.attachmentDownloadFailed,
            },
      stage: stage,
      // Local storage can recover after space is freed or a DB owner settles.
      retriable:
          stage == 'write' ||
          stage == 'db' ||
          (error is LoggableError &&
              error.errorCode == AppErrorCode.cryptoIsolateUnavailable),
      cause: error,
    );
  }

  @override
  final String errorCode;

  /// One of download, decrypt, verify, write, db.
  final String stage;

  /// Stage admitted to diagnostics after a retry cursor is read.
  static String diagnosticStage(Object? stage) =>
      attachmentDownloadStage(stage);

  /// Code admitted to diagnostics after a retry cursor is read.
  static String diagnosticCode(String errorCode) =>
      attachmentDownloadCode(errorCode);

  /// Projects attachment failures at logging boundaries.
  static Object forDiagnostics(Object error) {
    if (error is! AttachmentDownloadFailure) return error;
    final stage = diagnosticStage(error.stage);
    final code = diagnosticCode(error.errorCode);
    if (stage == error.stage && code == error.errorCode) return error;
    return AttachmentDownloadFailure(
      code,
      stage: stage,
      retriable: error.retriable,
      httpStatus: error.httpStatus,
      cause: error.cause,
    );
  }

  /// Whether a later automatic attempt can help without changing the row.
  final bool retriable;

  /// HTTP response status, if a response was received.
  final int? httpStatus;

  /// Local cause, never included in logs or persisted retry state.
  final Object? cause;

  /// A deadline expired; no definite transfer outcome is known.
  bool get timedOut =>
      errorCode == AppErrorCode.attachmentDownloadOutcomeUnknown ||
      errorCode == AppErrorCode.remoteBlobSignOutcomeUnknown;

  /// Authentication must recover before any more blobs are requested.
  bool get authRequired =>
      errorCode == AppErrorCode.attachmentDownloadAuthRequired;

  /// Neither store has the object.
  bool get unavailable =>
      errorCode == AppErrorCode.attachmentDownloadUnavailable;

  @override
  Map<String, LogValue> get fields => {
    if (cause case final RemoteBlobStoreException blobFailure)
      ...blobFailure.fields,
    'stage': LogValue.token(stage),
    'retriable': LogValue.flag(retriable),
    if (httpStatus != null) 'httpStatus': LogValue.count(httpStatus!),
  };

  @override
  String toString() => 'AttachmentDownloadFailure($stage, $errorCode)';
}
