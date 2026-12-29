// SPDX-License-Identifier: MIT
import '../errors/exceptions.dart';

/// Projects the stage of an attachment download or persisted retry cursor.
String attachmentDownloadStage(Object? stage) => switch (stage) {
  'download' || 'decrypt' || 'verify' || 'write' || 'db' => stage as String,
  _ => 'unknown',
};

/// Projects the code of an attachment download or persisted retry cursor.
String attachmentDownloadCode(Object? errorCode) => switch (errorCode) {
  AppErrorCode.attachmentDownloadFailed ||
  AppErrorCode.attachmentDecryptFailed ||
  AppErrorCode.attachmentMetadataInvalid ||
  AppErrorCode.attachmentWriteFailed ||
  AppErrorCode.attachmentDatabaseFailed ||
  AppErrorCode.attachmentBlobPathInvalid ||
  AppErrorCode.attachmentBlobTruncated ||
  AppErrorCode.attachmentSizeMismatch ||
  AppErrorCode.attachmentCiphertextPolicyUnclassified ||
  AppErrorCode.syncEncryptionFailureUnclassified ||
  AppErrorCode.cryptoIsolateUnavailable ||
  AppErrorCode.attachmentDownloadUnavailable ||
  AppErrorCode.attachmentDownloadAuthRequired ||
  AppErrorCode.attachmentDownloadOutcomeUnknown ||
  AppErrorCode.attachmentDownloadRateLimited ||
  AppErrorCode.attachmentDownloadHttpRejected ||
  AppErrorCode.attachmentDownloadServiceFailed ||
  AppErrorCode.remoteBlobFailureUnclassified ||
  AppErrorCode.remoteBlobSignOutcomeUnknown ||
  AppErrorCode.remoteBlobSignContractInvalid ||
  AppErrorCode.remoteBlobNetworkOutcomeUnknown => errorCode as String,
  _ => 'unknown',
};
