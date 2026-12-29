// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart' show StorageException;
import 'dart:typed_data';

import '../../core/errors/exceptions.dart';
import '../../core/async/bounded.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../logging/socket_fault.dart';
import 'sync_log.dart';

/// Opaque remote object storage used by sync for encrypted blobs.
///
/// Implementations must treat [key] as an already-authorized object key owned
/// by the current sync user. The bytes passed here are already encrypted by
/// [SyncEncryptionService]; blob stores must not inspect or transform them.
abstract class RemoteBlobStore {
  Future<bool> ensureAvailable();

  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  });

  Future<Uint8List> getObject(String key, {int? expectedSize});

  Future<void> deleteObjects(List<String> keys);

  Future<List<String>> listObjectKeys({required String prefix});
}

/// Generation-owned publication and durable remote cleanup capabilities.
/// Legacy object APIs remain available for reading and migrating old archives.
abstract interface class GenerationRemoteBlobStore {
  Future<String> putGenerationObject(
    String logicalKey,
    Uint8List bytes, {
    required int resetGeneration,
    String contentType = 'application/octet-stream',
  });

  Future<RemoteBlobCleanupReceipt> forgetWorkspaceHistory(String syncId);

  /// Returns a bounded count of service-owned unreferenced cleanup jobs.
  Future<int> getCleanupPendingCount();
}

/// A purge attempt retains unknown issued PUT obligations on the server.
/// [pendingCount] includes durable retries; deletion never proves settlement
/// of a previously issued upload capability.
final class RemoteBlobCleanupReceipt {
  const RemoteBlobCleanupReceipt({
    required this.deletedCount,
    required this.pendingCount,
  });
  final int deletedCount;
  final int pendingCount;
}

/// Adds a finite deadline to every operation of an underlying blob store.
///
/// Legacy storage is a fallback/maintenance path and must never hold the
/// foreground sync lock indefinitely. The underlying operations are idempotent
/// by key, so a late network completion after a client-side timeout is safe.
class BoundedRemoteBlobStore
    implements RemoteBlobStore, GenerationRemoteBlobStore {
  BoundedRemoteBlobStore(
    this._delegate, {
    this.timeout = const Duration(seconds: 20),
    this.maxDownloadTimeout = const Duration(minutes: 5),
    this.minimumDownloadBytesPerSecond = 256 * 1024,
  });

  final RemoteBlobStore _delegate;
  final Duration timeout;
  final Duration maxDownloadTimeout;
  final int minimumDownloadBytesPerSecond;

  Future<T> _bounded<T>(
    Future<T> Function() operation,
    String operationName, {
    Duration? operationTimeout,
  }) async {
    try {
      return operationName == 'download'
          ? await bounded(
              Future<T>.sync(operation),
              within: operationTimeout ?? timeout,
              onTimeout: LogEvents.syncAttachmentDownloadTimedOut,
              fields: {'stage': LogValue.token('download')},
            )
          : await Future<T>.sync(
              operation,
            ).timeout(operationTimeout ?? timeout);
    } on TimeoutException catch (error) {
      if (operationName == 'download') {
        throw RemoteBlobStoreException.fromDownloadError(error);
      }
      throw RemoteBlobStoreException(
        'Blob store $operationName timed out',
        error,
      );
    }
  }

  @override
  Future<bool> ensureAvailable() {
    return _bounded(_delegate.ensureAvailable, 'availability check');
  }

  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) {
    return _bounded(
      () => _delegate.putObject(key, bytes, contentType: contentType),
      'upload',
    );
  }

  GenerationRemoteBlobStore get _generationStore {
    final delegate = _delegate;
    if (delegate case final GenerationRemoteBlobStore generationStore) {
      return generationStore;
    } else {
      throw RemoteBlobStoreException('Generation-owned storage unavailable');
    }
  }

  @override
  Future<String> putGenerationObject(
    String logicalKey,
    Uint8List bytes, {
    required int resetGeneration,
    String contentType = 'application/octet-stream',
  }) => _bounded(
    () => _generationStore.putGenerationObject(
      logicalKey,
      bytes,
      resetGeneration: resetGeneration,
      contentType: contentType,
    ),
    'generation upload',
  );

  @override
  Future<RemoteBlobCleanupReceipt> forgetWorkspaceHistory(String syncId) =>
      _bounded(
        () => _generationStore.forgetWorkspaceHistory(syncId),
        'history cleanup',
      );

  @override
  Future<int> getCleanupPendingCount() =>
      _bounded(_generationStore.getCleanupPendingCount, 'cleanup status');

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) {
    return _bounded(
      () => _delegate.getObject(key, expectedSize: expectedSize),
      'download',
      operationTimeout: _downloadTimeout(expectedSize),
    );
  }

  Duration _downloadTimeout(int? expectedSize) {
    if (expectedSize == null || expectedSize <= 0) return timeout;

    // Legacy downloads use a whole-operation deadline. Budget at least
    // 256 KiB/s of expected plaintext, never less than the normal 20-second
    // operation bound and never more than five minutes. A 50 MiB attachment
    // therefore gets 200 seconds, while a genuinely stuck transfer remains
    // finite. The encrypted wire payload is larger, so this is deliberately a
    // conservative throughput floor.
    final transferMicros =
        (expectedSize * Duration.microsecondsPerSecond +
            minimumDownloadBytesPerSecond -
            1) ~/
        minimumDownloadBytesPerSecond;
    final scaled = Duration(microseconds: transferMicros);
    if (scaled <= timeout) return timeout;
    if (scaled >= maxDownloadTimeout) return maxDownloadTimeout;
    return scaled;
  }

  @override
  Future<void> deleteObjects(List<String> keys) {
    return _bounded(() => _delegate.deleteObjects(keys), 'delete');
  }

  @override
  Future<List<String>> listObjectKeys({required String prefix}) {
    return _bounded(() => _delegate.listObjectKeys(prefix: prefix), 'list');
  }
}

/// Exception raised when a remote sync blob-store operation fails.
enum RemoteBlobStoreFailureSubtype {
  unknown('remote_blob_store'),
  signTimeout('sign_timeout'),
  signHttp4xx('sign_http_4xx'),
  signHttp5xx('sign_http_5xx'),
  signContract('sign_contract'),
  putConnectTimeout('put_connect_timeout'),
  putSendTimeout('put_send_timeout'),
  putReceiveTimeout('put_receive_timeout'),
  putHttp408('put_http_408'),
  putHttp403('put_http_403'),
  putHttp429('put_http_429'),
  putHttp4xx('put_http_4xx'),
  putHttp5xx('put_http_5xx'),
  wireSizeRejected('wire_size_rejected'),
  network('network'),
  getNotFound('get_not_found'),
  getAuth('get_auth'),
  getTimeout('get_timeout'),
  getRateLimited('get_rate_limited'),
  getHttp4xx('get_http_4xx'),
  getHttp5xx('get_http_5xx');

  const RemoteBlobStoreFailureSubtype(this.token);

  /// Bounded, privacy-safe diagnostic value. Never contains request data.
  final String token;
}

/// The finite storage RPC actions, independent of object names or URLs.
enum RemoteBlobAction {
  unknown,
  get,
  put,
  signUpload,
  signDownload,
  finalizeUpload,
  delete,
  list,
  historyCleanup,
  cleanupStatus,
}

/// Represents a remote sync blob-store failure with privacy-safe classification
/// and retry metadata; untyped failures conservatively remain non-retriable.
class RemoteBlobStoreException with LoggableError implements Exception {
  RemoteBlobStoreException(this.message, [this.cause])
    : subtype = RemoteBlobStoreFailureSubtype.unknown,
      isRetriable = false,
      httpStatus = null,
      action = RemoteBlobAction.unknown,
      sourceFailureRef = SyncLog.ref(SyncLog.newRunId());

  RemoteBlobStoreException.typed(
    this.message, {
    required this.subtype,
    required this.isRetriable,
    this.cause,
    this.httpStatus,
    this.action = RemoteBlobAction.unknown,
    String? sourceFailureRef,
  }) : sourceFailureRef = sourceFailureRef ?? SyncLog.ref(SyncLog.newRunId());

  /// Classifies a download without retaining HTTP bodies in diagnostics.
  factory RemoteBlobStoreException.fromDownloadError(
    Object error, {
    int? status,
  }) {
    if (error is RemoteBlobStoreException && status == null) {
      return error.action == RemoteBlobAction.unknown
          ? error.withAction('get')
          : error;
    }
    status ??= switch (error) {
      DioException() => error.response?.statusCode,
      StorageException() => int.tryParse(error.statusCode ?? ''),
      _ => null,
    };
    final timeout =
        error is TimeoutException ||
        (error is DioException &&
            {
              DioExceptionType.connectionTimeout,
              DioExceptionType.sendTimeout,
              DioExceptionType.receiveTimeout,
              DioExceptionType.transformTimeout,
            }.contains(error.type));
    final network =
        error is SocketException ||
        error is HttpException ||
        error is HandshakeException ||
        error is ClientException ||
        (error is DioException &&
            {
              DioExceptionType.connectionError,
              DioExceptionType.unknown,
            }.contains(error.type));
    final subtype = switch (status) {
      404 || 410 => RemoteBlobStoreFailureSubtype.getNotFound,
      401 || 403 => RemoteBlobStoreFailureSubtype.getAuth,
      408 => RemoteBlobStoreFailureSubtype.getTimeout,
      429 => RemoteBlobStoreFailureSubtype.getRateLimited,
      final int code when code >= 500 =>
        RemoteBlobStoreFailureSubtype.getHttp5xx,
      final int code when code >= 400 =>
        RemoteBlobStoreFailureSubtype.getHttp4xx,
      _ when timeout => RemoteBlobStoreFailureSubtype.getTimeout,
      _ when network => RemoteBlobStoreFailureSubtype.network,
      _ => RemoteBlobStoreFailureSubtype.unknown,
    };
    return RemoteBlobStoreException.typed(
      'Attachment blob download did not complete',
      subtype: subtype,
      isRetriable:
          timeout ||
          network ||
          status == 408 ||
          status == 429 ||
          (status != null && status >= 500),
      httpStatus: status,
      cause: error,
      action: RemoteBlobAction.get,
    );
  }

  final String message;
  final Object? cause;

  /// The storage action that failed, without its arguments.
  final RemoteBlobAction action;

  /// Shared with the source and the UI's observation of that same failure.
  final String sourceFailureRef;

  /// DNS and lost-route failures can retry when the app resumes.
  bool get knownOffline => isRetriable && isKnownNetworkLoss(cause);

  /// A deadline leaves the remote operation's completion unknown.
  bool get timedOut =>
      httpStatus == 408 ||
      socketFaultKind(cause) == SocketFaultKind.timeout ||
      const {
        RemoteBlobStoreFailureSubtype.signTimeout,
        RemoteBlobStoreFailureSubtype.getTimeout,
        RemoteBlobStoreFailureSubtype.putConnectTimeout,
        RemoteBlobStoreFailureSubtype.putSendTimeout,
        RemoteBlobStoreFailureSubtype.putReceiveTimeout,
        RemoteBlobStoreFailureSubtype.putHttp408,
      }.contains(subtype);

  /// Logical blob phase; the full-sync receipt also carries its engine phase.
  String get syncPhase => switch (action) {
    RemoteBlobAction.signDownload || RemoteBlobAction.get => 'download',
    RemoteBlobAction.signUpload ||
    RemoteBlobAction.finalizeUpload ||
    RemoteBlobAction.put => 'upload',
    RemoteBlobAction.unknown => 'unknown',
    _ => 'cleanup',
  };

  /// Adds the source action without losing failure identity or retry policy.
  RemoteBlobStoreException withAction(String value) =>
      RemoteBlobStoreException.typed(
        message,
        subtype: subtype,
        isRetriable: isRetriable,
        cause: cause,
        httpStatus: httpStatus,
        sourceFailureRef: sourceFailureRef,
        action: switch (value) {
          'get' => RemoteBlobAction.get,
          'put' => RemoteBlobAction.put,
          'sign-download' => RemoteBlobAction.signDownload,
          'sign-upload' => RemoteBlobAction.signUpload,
          'finalize-upload' => RemoteBlobAction.finalizeUpload,
          'delete' => RemoteBlobAction.delete,
          'list' => RemoteBlobAction.list,
          'forget-workspace' ||
          'forget-workspace-history' => RemoteBlobAction.historyCleanup,
          'cleanup-status' => RemoteBlobAction.cleanupStatus,
          _ => RemoteBlobAction.unknown,
        },
      );

  /// HTTP status, when the server returned one. Never includes a URL or body.
  final int? httpStatus;
  final RemoteBlobStoreFailureSubtype subtype;
  final bool isRetriable;

  @override
  String get errorCode => switch (subtype) {
    RemoteBlobStoreFailureSubtype.getNotFound =>
      AppErrorCode.attachmentDownloadUnavailable,
    RemoteBlobStoreFailureSubtype.getAuth =>
      AppErrorCode.attachmentDownloadAuthRequired,
    RemoteBlobStoreFailureSubtype.getTimeout =>
      AppErrorCode.attachmentDownloadOutcomeUnknown,
    RemoteBlobStoreFailureSubtype.getRateLimited =>
      AppErrorCode.attachmentDownloadRateLimited,
    RemoteBlobStoreFailureSubtype.getHttp4xx =>
      AppErrorCode.attachmentDownloadHttpRejected,
    RemoteBlobStoreFailureSubtype.getHttp5xx =>
      AppErrorCode.attachmentDownloadServiceFailed,
    RemoteBlobStoreFailureSubtype.unknown =>
      AppErrorCode.remoteBlobFailureUnclassified,
    RemoteBlobStoreFailureSubtype.signTimeout =>
      AppErrorCode.remoteBlobSignOutcomeUnknown,
    RemoteBlobStoreFailureSubtype.signHttp4xx =>
      AppErrorCode.remoteBlobSignRequestRejected,
    RemoteBlobStoreFailureSubtype.signHttp5xx =>
      AppErrorCode.remoteBlobSignServiceFailed,
    RemoteBlobStoreFailureSubtype.signContract =>
      AppErrorCode.remoteBlobSignContractInvalid,
    RemoteBlobStoreFailureSubtype.putConnectTimeout =>
      AppErrorCode.remoteBlobPutConnectOutcomeUnknown,
    RemoteBlobStoreFailureSubtype.putSendTimeout =>
      AppErrorCode.remoteBlobPutSendOutcomeUnknown,
    RemoteBlobStoreFailureSubtype.putReceiveTimeout =>
      AppErrorCode.remoteBlobPutResponseOutcomeUnknown,
    RemoteBlobStoreFailureSubtype.putHttp408 =>
      AppErrorCode.remoteBlobPutHttpTimeoutOutcomeUnknown,
    RemoteBlobStoreFailureSubtype.putHttp403 =>
      AppErrorCode.remoteBlobPutForbidden,
    RemoteBlobStoreFailureSubtype.putHttp429 =>
      AppErrorCode.remoteBlobPutRateLimited,
    RemoteBlobStoreFailureSubtype.putHttp4xx =>
      AppErrorCode.remoteBlobPutRequestRejected,
    RemoteBlobStoreFailureSubtype.putHttp5xx =>
      AppErrorCode.remoteBlobPutServiceOutcomeUnknown,
    RemoteBlobStoreFailureSubtype.wireSizeRejected =>
      AppErrorCode.remoteBlobWireSizeRejected,
    RemoteBlobStoreFailureSubtype.network =>
      AppErrorCode.remoteBlobNetworkOutcomeUnknown,
  };

  @override
  Map<String, LogValue> get fields => {
    'errorCode': LogValue.errorCode(errorCode),
    'blobAction': LogValue.name(action),
    'syncPhase': LogValue.token(syncPhase),
    'sourceFailureRef': LogValue.token(sourceFailureRef),
    'socketFault': LogValue.name(socketFaultKind(cause)),
    'failureSubtype': LogValue.name(subtype),
    'retriable': LogValue.flag(isRetriable),
    if (httpStatus != null) 'httpStatus': LogValue.count(httpStatus!),
  };

  @override
  String toString() => 'RemoteBlobStoreException($errorCode)';
}
