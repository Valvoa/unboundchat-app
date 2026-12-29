// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart'
    show FunctionException, HttpMethod, SupabaseClient;

import '../../core/network/http_client_factory.dart';
import '../../core/async/bounded.dart';
import '../api/api_logging_interceptor.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'attachment_sync_operation.dart';
import 'remote_blob_store.dart';

typedef BlobFunctionInvoker =
    Future<Map<String, dynamic>> Function(
      String action,
      Map<String, dynamic> body,
    );
typedef BlobRetryDelay = Future<void> Function(Duration duration);
typedef BlobRetryJitter = double Function();

/// Remote blob store that uses a Supabase Edge Function to mint short-lived
/// S3-compatible presigned URLs. Object storage credentials stay server-side.
class PresignedS3BlobStore
    implements RemoteBlobStore, GenerationRemoteBlobStore {
  PresignedS3BlobStore({
    required SupabaseClient supabase,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
    String functionName = 'sync-blob-storage',
    BlobFunctionInvoker? invokeFunction,
    BlobRetryDelay? retryDelay,
    BlobRetryJitter? retryJitter,
  }) : _supabase = supabase,
       _dio = dio ?? httpClientFactory(),
       _functionName = functionName,
       _invokeFunction = invokeFunction,
       _retryDelay = retryDelay ?? _defaultRetryDelay,
       _retryJitter = retryJitter ?? Random().nextDouble {
    ApiLoggingInterceptor.attachTo(_dio);
  }

  final SupabaseClient _supabase;
  final Dio _dio;
  final String _functionName;
  final BlobFunctionInvoker? _invokeFunction;
  final BlobRetryDelay _retryDelay;
  final BlobRetryJitter _retryJitter;

  static const _maxDeleteKeysPerRequest = 1000;
  static const _maxUploadAttempts = 3;
  static const _retryBaseDelay = Duration(milliseconds: 500);

  /// Uploads are budgeted for at least 1 Mbit/s (128 KiB/s), plus 30 seconds
  /// for scheduling and short stalls. The largest supported wire envelope
  /// therefore remains below the server's 15-minute signed-URL lifetime.
  static const uploadMinimumBytesPerSecond = 128 * 1024;
  static const uploadBaseAllowance = Duration(seconds: 30);

  static Duration uploadSendTimeoutForBytes(int byteLength) {
    if (byteLength < 0) {
      throw ArgumentError.value(
        byteLength,
        'byteLength',
        'must be non-negative',
      );
    }
    final transferSeconds =
        (byteLength + uploadMinimumBytesPerSecond - 1) ~/
        uploadMinimumBytesPerSecond;
    return uploadBaseAllowance + Duration(seconds: transferSeconds);
  }

  /// Budget encrypted wire expansion and a 128 KiB/s transfer, with the
  /// existing two-minute stall allowance as a floor. Unknown sizes receive
  /// the finite maximum so migrations and large attachment reads remain valid.
  static Duration downloadTimeoutForBytes(int? expectedSize) {
    const maximum = Duration(minutes: 10);
    const minimum = Duration(minutes: 2);
    if (expectedSize == null || expectedSize < 0) return maximum;
    final wireBytes = (expectedSize * 4 + 2) ~/ 3 + 1024;
    final scaled = uploadSendTimeoutForBytes(wireBytes);
    if (scaled < minimum) return minimum;
    return scaled > maximum ? maximum : scaled;
  }

  static Future<void> _defaultRetryDelay(Duration duration) {
    return Future<void>.delayed(duration);
  }

  @override
  Future<bool> ensureAvailable() async => true;

  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) async {
    await _putObject(key, bytes, contentType: contentType);
  }

  @override
  Future<String> putGenerationObject(
    String logicalKey,
    Uint8List bytes, {
    required int resetGeneration,
    String contentType = 'application/octet-stream',
  }) {
    if (resetGeneration < 0) {
      throw ArgumentError.value(resetGeneration, 'resetGeneration');
    }
    return _putObject(
      logicalKey,
      bytes,
      contentType: contentType,
      resetGeneration: resetGeneration,
    );
  }

  Future<String> _putObject(
    String key,
    Uint8List bytes, {
    required String contentType,
    int? resetGeneration,
  }) async {
    for (var attempt = 0; attempt < _maxUploadAttempts; attempt++) {
      AttachmentSyncOperation.requireCurrent();
      try {
        return await _signAndPut(
          key,
          bytes,
          contentType,
          resetGeneration: resetGeneration,
        );
      } on RemoteBlobStoreException catch (caught, stackTrace) {
        AttachmentSyncOperation.requireCurrent();
        final error = caught.action != RemoteBlobAction.unknown
            ? caught
            : caught.withAction(
                caught.subtype == RemoteBlobStoreFailureSubtype.signContract
                    ? 'sign-upload'
                    : 'put',
              );
        final timedOut = error.timedOut;
        final hasRetry = attempt + 1 < _maxUploadAttempts;
        if (hasRetry && error.isRetriable) {
          final delay = _retryDelayForAttempt(attempt);
          AppLogger.instance.event(
            timedOut
                ? LogEvents.syncRemoteBlobTimedOut
                : LogEvents.apiProviderDegraded,
            fields: {
              'operation': LogValue.token('blob_put'),
              'provider': LogValue.token('s3'),
              'phase': LogValue.token('retry_scheduled'),
              'attempt': LogValue.count(attempt + 1),
              'retryDelayMs': LogValue.elapsed(delay),
            },
            error: error,
          );
          await _retryDelay(delay);
          continue;
        }
        // The final receipt preserves unknown timeout outcomes. The HTTP
        // interceptor already knows that this caller owns retry reporting.
        AppLogger.instance.event(
          timedOut
              ? LogEvents.syncRemoteBlobTimedOut
              : LogEvents.apiProviderFailed,
          fields: {
            'operation': LogValue.token('blob_put'),
            'provider': LogValue.token('s3'),
            'attempt': LogValue.count(attempt + 1),
          },
          error: error,
        );
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
    throw StateError('Upload attempts exhausted');
  }

  Future<String> _signAndPut(
    String key,
    Uint8List bytes,
    String contentType, {
    int? resetGeneration,
  }) async {
    final signed = await _invoke('sign-upload', {
      'key': key,
      'contentType': contentType,
      'contentLength': bytes.length,
      if (resetGeneration != null) 'resetGeneration': '$resetGeneration',
    });
    final storageKey = resetGeneration == null
        ? key
        : _requireGenerationKey(signed, key, resetGeneration);
    final url = _requireString(signed, 'url');
    final signedHeaders = _requireStringMap(signed, 'headers');
    final signedLength = signedHeaders[Headers.contentLengthHeader];
    final signedContentType = signedHeaders[Headers.contentTypeHeader];
    if (signedLength != bytes.length.toString() ||
        signedContentType != contentType) {
      throw RemoteBlobStoreException.typed(
        'S3 upload signature returned an invalid header contract',
        action: RemoteBlobAction.signUpload,
        subtype: RemoteBlobStoreFailureSubtype.signContract,
        isRetriable: false,
      );
    }

    AttachmentSyncOperation.requireCurrent();
    try {
      await _dio.put<void>(
        url,
        data: bytes,
        cancelToken: AttachmentSyncOperation.current?.cancelToken,
        options: Options(
          headers: {
            Headers.contentLengthHeader: signedLength,
            Headers.contentTypeHeader: signedContentType,
          },
          connectTimeout: const Duration(seconds: 20),
          sendTimeout: uploadSendTimeoutForBytes(bytes.length),
          receiveTimeout: const Duration(minutes: 2),
          // putObject logs the terminal failure of every attempt itself.
          extra: {apiCallerRetriesFailureOption: true},
        ),
      );
    } on DioException catch (error) {
      AttachmentSyncOperation.requireCurrent();
      throw _classifyPutFailure(error);
    } catch (error) {
      AttachmentSyncOperation.requireCurrent();
      throw RemoteBlobStoreException.typed(
        'S3 upload failed',
        action: RemoteBlobAction.put,
        subtype: RemoteBlobStoreFailureSubtype.unknown,
        isRetriable: false,
        cause: error,
      );
    }
    AttachmentSyncOperation.requireCurrent();
    if (resetGeneration != null) {
      final finalized = await _invoke('finalize-upload', {
        'storageKey': storageKey,
        'resetGeneration': '$resetGeneration',
      });
      if (_requireGenerationKey(finalized, key, resetGeneration) !=
          storageKey) {
        throw RemoteBlobStoreException('Upload finalization changed object');
      }
    }
    return storageKey;
  }

  String _requireGenerationKey(
    Map<String, dynamic> response,
    String logicalKey,
    int generation,
  ) {
    final key = _requireString(response, 'storageKey');
    final slash = logicalKey.indexOf('/');
    final owner = slash < 1 ? '' : logicalKey.substring(0, slash);
    final prefix = '$owner/.sync-generation/$generation/';
    final suffix = slash < 0 ? '' : logicalKey.substring(slash + 1);
    final uploadAndPath = key.startsWith(prefix)
        ? key.substring(prefix.length)
        : '';
    final uploadSlash = uploadAndPath.indexOf('/');
    final uploadId = uploadSlash < 0
        ? ''
        : uploadAndPath.substring(0, uploadSlash);
    if (response['resetGeneration'] != '$generation' ||
        owner.isEmpty ||
        key.length > 1024 ||
        !RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(uploadId) ||
        uploadAndPath.substring(uploadSlash + 1) != suffix ||
        RegExp(r'[\x00-\x20\x7f\\%]').hasMatch(key) ||
        key.contains('..') ||
        key.split('/').any((part) => part.isEmpty || part == '.')) {
      throw RemoteBlobStoreException('Invalid generation object contract');
    }
    return key;
  }

  @override
  Future<RemoteBlobCleanupReceipt> forgetWorkspaceHistory(String syncId) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(syncId)) {
      throw ArgumentError.value(syncId, 'syncId');
    }
    final response = await _invoke('forget-workspace', {'syncId': syncId});
    final deleted = response['deleted'];
    final pending = response['pending'];
    if (deleted is! int ||
        deleted < 0 ||
        deleted > 10000 ||
        pending is! int ||
        pending < 0 ||
        pending > 10000) {
      throw RemoteBlobStoreException('Invalid history cleanup receipt');
    }
    return RemoteBlobCleanupReceipt(
      deletedCount: deleted,
      pendingCount: pending,
    );
  }

  @override
  Future<int> getCleanupPendingCount() async {
    final response = await _invoke('cleanup-status', {});
    final pending = response['pending'];
    if (pending is! int || pending < 0 || pending > 4097) {
      throw RemoteBlobStoreException('Invalid cleanup status');
    }
    return pending;
  }

  Duration _retryDelayForAttempt(int attempt) {
    final exponentialMs = _retryBaseDelay.inMilliseconds * (1 << attempt);
    final boundedJitter = _retryJitter().clamp(0.0, 1.0);
    final jitterFactor = 0.75 + (boundedJitter * 0.5);
    return Duration(milliseconds: (exponentialMs * jitterFactor).round());
  }

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) async {
    final signed = await _invoke('sign-download', {'key': key});
    final url = _requireString(signed, 'url');
    AttachmentSyncOperation.requireCurrent();

    final cancellation = CancelToken();
    final detach = AttachmentSyncOperation.current?.bindTransport(cancellation);
    RemoteBlobStoreException? failure;
    try {
      final request = _dio.get<List<int>>(
        url,
        cancelToken: cancellation,
        options: Options(
          responseType: ResponseType.bytes,
          connectTimeout: const Duration(seconds: 20),
          receiveTimeout: const Duration(minutes: 2),
        ),
      );
      final Response<List<int>> response;
      try {
        response = await bounded(
          request,
          within: downloadTimeoutForBytes(expectedSize),
          onTimeout: LogEvents.syncAttachmentDownloadTimedOut,
          reportError: (error, elapsed) {
            AttachmentSyncOperation.requireCurrent();
            final classified = RemoteBlobStoreException.fromDownloadError(
              error,
            );
            failure = classified;
            AppLogger.instance.event(
              classified.timedOut
                  ? LogEvents.syncAttachmentDownloadTimedOut
                  : LogEvents.syncRemoteBlobDegraded,
              fields: {
                'stage': LogValue.token('download'),
                'elapsedMs': LogValue.elapsed(elapsed),
              },
              error: classified,
            );
          },
          fields: {'stage': LogValue.token('download')},
        );
      } on TimeoutException catch (error) {
        // Cancel the actual transfer before returning the unknown outcome.
        // This request only owns encrypted bytes; it cannot publish local files.
        cancellation.cancel(error);
        rethrow;
      }
      final data = response.data;
      AttachmentSyncOperation.requireCurrent();
      if (data == null) {
        throw RemoteBlobStoreException('S3 download returned no data');
      }
      return Uint8List.fromList(data);
    } catch (error) {
      AttachmentSyncOperation.requireCurrent();
      throw failure ?? RemoteBlobStoreException.fromDownloadError(error);
    } finally {
      detach?.call();
    }
  }

  @override
  Future<void> deleteObjects(List<String> keys) async {
    if (keys.isEmpty) return;
    for (
      var offset = 0;
      offset < keys.length;
      offset += _maxDeleteKeysPerRequest
    ) {
      final proposedEnd = offset + _maxDeleteKeysPerRequest;
      final end = proposedEnd < keys.length ? proposedEnd : keys.length;
      await _invoke('delete', {'keys': keys.sublist(offset, end)});
    }
  }

  @override
  Future<List<String>> listObjectKeys({required String prefix}) async {
    final response = await _invoke('list', {'prefix': prefix});
    final keys = response['keys'];
    if (keys is! List) {
      throw RemoteBlobStoreException('S3 list response missing keys');
    }
    return keys.whereType<String>().toList(growable: false);
  }

  Future<Map<String, dynamic>> _invoke(
    String action,
    Map<String, dynamic> body,
  ) async {
    AttachmentSyncOperation.requireCurrent();
    try {
      final result = await _invokeRaw(action, body);
      AttachmentSyncOperation.requireCurrent();
      return result;
    } on RemoteBlobStoreException catch (error) {
      AttachmentSyncOperation.requireCurrent();
      final failure = error.withAction(action);
      AppLogger.instance.event(
        failure.timedOut
            ? LogEvents.syncRemoteBlobTimedOut
            : LogEvents.syncRemoteBlobDegraded,
        fields: {
          'retryState': LogValue.token(
            failure.knownOffline
                ? 'on_resume'
                : failure.isRetriable
                ? 'backoff'
                : 'blocked',
          ),
        },
        error: failure,
      );
      throw failure;
    }
  }

  Future<Map<String, dynamic>> _invokeRaw(
    String action,
    Map<String, dynamic> body,
  ) async {
    try {
      final invokeFunction = _invokeFunction;
      if (invokeFunction != null) return await invokeFunction(action, body);
      final response = await _supabase.functions
          .invoke(
            _functionName,
            method: HttpMethod.post,
            body: {'action': action, ...body},
          )
          .timeout(const Duration(seconds: 20));

      if (response.status < 200 || response.status >= 300) {
        throw _classifyFunctionHttpFailure(
          action: action,
          status: response.status,
          data: response.data,
        );
      }

      final data = response.data;
      if (data is Map<String, dynamic>) return data;
      if (data is Map) return Map<String, dynamic>.from(data);
      throw RemoteBlobStoreException.typed(
        'Blob function returned invalid payload',
        subtype: RemoteBlobStoreFailureSubtype.signContract,
        isRetriable: false,
      );
    } on TimeoutException catch (error) {
      throw RemoteBlobStoreException.typed(
        'Blob function call timed out',
        subtype: RemoteBlobStoreFailureSubtype.signTimeout,
        isRetriable: true,
        cause: error,
      );
    } on FunctionException catch (error) {
      throw _classifyFunctionHttpFailure(
        action: action,
        status: error.status,
        data: error.details,
      );
    } on RemoteBlobStoreException {
      rethrow;
    } catch (error) {
      final isNetworkFailure =
          error is SocketException ||
          error is HttpException ||
          error is HandshakeException ||
          error is ClientException;
      throw RemoteBlobStoreException.typed(
        'Blob function call failed',
        subtype: isNetworkFailure
            ? RemoteBlobStoreFailureSubtype.network
            : RemoteBlobStoreFailureSubtype.unknown,
        isRetriable: isNetworkFailure,
        cause: error,
      );
    }
  }

  RemoteBlobStoreException _classifyFunctionHttpFailure({
    required String action,
    required int status,
    Object? data,
  }) {
    final wireSizeRejected =
        action == 'sign-upload' &&
        status == 400 &&
        data is Map &&
        data['error'] == 'invalid_content_length';
    if (wireSizeRejected) {
      return RemoteBlobStoreException.typed(
        'Blob function rejected the upload length',
        subtype: RemoteBlobStoreFailureSubtype.wireSizeRejected,
        isRetriable: false,
        httpStatus: status,
        cause: data,
      );
    }
    if (action == 'sign-download') {
      return RemoteBlobStoreException.fromDownloadError(
        const FormatException('Download signing request rejected'),
        status: status,
      );
    }
    if (status == 408) {
      return RemoteBlobStoreException.typed(
        'Blob function request timed out',
        subtype: RemoteBlobStoreFailureSubtype.signTimeout,
        isRetriable: true,
        httpStatus: status,
        cause: data,
      );
    }
    if (status >= 500) {
      return RemoteBlobStoreException.typed(
        'Blob function returned HTTP $status',
        subtype: RemoteBlobStoreFailureSubtype.signHttp5xx,
        isRetriable: true,
        httpStatus: status,
        cause: data,
      );
    }
    return RemoteBlobStoreException.typed(
      'Blob function returned HTTP $status',
      subtype: RemoteBlobStoreFailureSubtype.signHttp4xx,
      isRetriable: status == 408 || status == 429,
      httpStatus: status,
      cause: data,
    );
  }

  RemoteBlobStoreException _classifyPutFailure(DioException error) {
    final status = error.response?.statusCode;
    if (error.type == DioExceptionType.badResponse && status != null) {
      if (status == 408) {
        return RemoteBlobStoreException.typed(
          'S3 upload returned HTTP 408',
          subtype: RemoteBlobStoreFailureSubtype.putHttp408,
          isRetriable: true,
          httpStatus: status,
          action: RemoteBlobAction.put,
          cause: error,
        );
      }
      if (status == 403) {
        return RemoteBlobStoreException.typed(
          'S3 upload returned HTTP 403',
          subtype: RemoteBlobStoreFailureSubtype.putHttp403,
          isRetriable: false,
          httpStatus: status,
          action: RemoteBlobAction.put,
          cause: error,
        );
      }
      if (status == 429) {
        return RemoteBlobStoreException.typed(
          'S3 upload returned HTTP 429',
          subtype: RemoteBlobStoreFailureSubtype.putHttp429,
          isRetriable: true,
          httpStatus: status,
          action: RemoteBlobAction.put,
          cause: error,
        );
      }
      if (status >= 500) {
        return RemoteBlobStoreException.typed(
          'S3 upload returned HTTP $status',
          subtype: RemoteBlobStoreFailureSubtype.putHttp5xx,
          isRetriable: true,
          httpStatus: status,
          action: RemoteBlobAction.put,
          cause: error,
        );
      }
      return RemoteBlobStoreException.typed(
        'S3 upload returned HTTP $status',
        subtype: RemoteBlobStoreFailureSubtype.putHttp4xx,
        isRetriable: false,
        httpStatus: status,
        action: RemoteBlobAction.put,
        cause: error,
      );
    }

    final subtype = switch (error.type) {
      DioExceptionType.connectionTimeout =>
        RemoteBlobStoreFailureSubtype.putConnectTimeout,
      DioExceptionType.sendTimeout =>
        RemoteBlobStoreFailureSubtype.putSendTimeout,
      DioExceptionType.receiveTimeout || DioExceptionType.transformTimeout =>
        RemoteBlobStoreFailureSubtype.putReceiveTimeout,
      DioExceptionType.connectionError ||
      DioExceptionType.badCertificate ||
      DioExceptionType.unknown => RemoteBlobStoreFailureSubtype.network,
      DioExceptionType.cancel ||
      DioExceptionType.badResponse => RemoteBlobStoreFailureSubtype.unknown,
    };
    final retriable = switch (error.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout ||
      DioExceptionType.transformTimeout ||
      DioExceptionType.connectionError ||
      DioExceptionType.badCertificate ||
      DioExceptionType.unknown => true,
      DioExceptionType.cancel || DioExceptionType.badResponse => false,
    };
    return RemoteBlobStoreException.typed(
      'S3 upload failed',
      subtype: subtype,
      isRetriable: retriable,
      httpStatus: status,
      action: RemoteBlobAction.put,
      cause: error,
    );
  }

  String _requireString(Map<String, dynamic> map, String key) {
    final value = map[key];
    if (value is String && value.isNotEmpty) return value;
    throw RemoteBlobStoreException.typed(
      'Blob function response missing $key',
      subtype: RemoteBlobStoreFailureSubtype.signContract,
      isRetriable: false,
    );
  }

  Map<String, String> _requireStringMap(Map<String, dynamic> map, String key) {
    final value = map[key];
    if (value is! Map) {
      throw RemoteBlobStoreException.typed(
        'Blob function response missing $key',
        subtype: RemoteBlobStoreFailureSubtype.signContract,
        isRetriable: false,
      );
    }
    final result = <String, String>{};
    for (final entry in value.entries) {
      if (entry.key is! String || entry.value is! String) {
        throw RemoteBlobStoreException.typed(
          'Blob function response has invalid $key',
          subtype: RemoteBlobStoreFailureSubtype.signContract,
          isRetriable: false,
        );
      }
      result[(entry.key as String).toLowerCase()] = entry.value as String;
    }
    return result;
  }
}
