// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aws_common/aws_common.dart';
import 'package:aws_signature_v4/aws_signature_v4.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';
import '../../../core/local_data/local_data_identity.dart';

import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../storage/secure_storage_service.dart';
import '../backup_file_service.dart';
import '../backup_models.dart';
import 'cloud_provider.dart';
import 'transport_stall.dart';

/// Cloud-backup provider for S3-compatible object storage destinations.
class S3BackupProvider extends BaseCloudProvider
    implements CancellableBackupUploadProvider {
  static const _defaultMaximumListPages = 50;

  @visibleForTesting
  static const defaultTransportStallTimeout = Duration(seconds: 45);

  S3BackupProvider({
    SecureStorageService? secureStorage,
    @visibleForTesting Object Function(String fileId)? downloadResponse,
    @visibleForTesting
    Object Function(AWSBaseHttpRequest request)? signedResponse,
    @visibleForTesting
    int maximumDownloadSizeBytes = BackupFileService.maximumBackupSizeBytes,
    @visibleForTesting int maximumListPages = _defaultMaximumListPages,
    @visibleForTesting
    Duration transportStallTimeout = defaultTransportStallTimeout,
  }) : _secureStorage = secureStorage ?? SecureStorageService(),
       _downloadResponse = downloadResponse,
       _signedResponse = signedResponse,
       _maximumDownloadSizeBytes = maximumDownloadSizeBytes,
       _maximumListPages = maximumListPages,
       _transportStallTimeout = transportStallTimeout {
    if (maximumListPages < 1) {
      throw ArgumentError.value(
        maximumListPages,
        'maximumListPages',
        'must be positive',
      );
    }
    if (transportStallTimeout <= Duration.zero) {
      throw ArgumentError.value(
        transportStallTimeout,
        'transportStallTimeout',
        'must be positive',
      );
    }
  }

  final SecureStorageService _secureStorage;
  final Object Function(String fileId)? _downloadResponse;
  final Object Function(AWSBaseHttpRequest request)? _signedResponse;
  final int _maximumDownloadSizeBytes;
  final int _maximumListPages;
  final Duration _transportStallTimeout;
  String get _configKey => localDataPreferenceKey(
    _secureStorage.localDataIdentity,
    S3BackupConfig.prefsKey,
  );
  final _serviceConfiguration = S3ServiceConfiguration(signPayload: false);

  @override
  CloudProviderType get type => CloudProviderType.s3;

  @override
  String get displayName => 'S3';

  @override
  String get iconAsset => 'assets/icons/cloud.png';

  @override
  Future<bool> isAuthenticated() async {
    final config = await getConfig();
    final credentials = await getCredentials();
    return config?.isComplete == true && credentials?.isComplete == true;
  }

  @override
  Future<AuthResult> signIn() async {
    try {
      await testConnection();
      return AuthResult.success();
    } catch (e) {
      return AuthResult.error(_sanitizeError(e));
    }
  }

  @override
  Future<void> signOut() async {
    await clearConfig();
  }

  @override
  Future<CloudUserInfo?> getUserInfo() async {
    final config = await getConfig();
    if (config == null) return null;
    return CloudUserInfo(displayName: config.bucket, email: config.endpoint);
  }

  @override
  Future<StorageQuota?> getStorageQuota() async => null;

  static const _completeConfigKey = 's3_backup_complete_config_v1';

  Future<Map<String, dynamic>?> _readCompleteConfig() async {
    final raw = await _secureStorage.read(_completeConfigKey);
    return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  }

  Future<S3BackupConfig?> getConfig() async {
    final complete = await _readCompleteConfig();
    if (complete != null) {
      final config = complete['config'] as Map<String, dynamic>?;
      return config == null ? null : S3BackupConfig.fromJson(config);
    }
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_configKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      return S3BackupConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupProviderConfigDegraded,
        fields: {'provider': LogValue.name(CloudProviderType.s3)},
        error: e,
      );
      return null;
    }
  }

  Future<S3BackupCredentials?> getCredentials() async {
    final complete = await _readCompleteConfig();
    if (complete != null) {
      final values = complete['credentials'] as Map<String, dynamic>?;
      if (values == null) return null;
      return S3BackupCredentials(
        accessKeyId: values['accessKeyId'] as String,
        secretAccessKey: values['secretAccessKey'] as String,
        sessionToken: values['sessionToken'] as String?,
      );
    }
    final accessKeyId = await _secureStorage.read(
      S3BackupConfig.accessKeyIdKey,
    );
    final secretAccessKey = await _secureStorage.read(
      S3BackupConfig.secretAccessKeyKey,
    );
    final sessionToken = await _secureStorage.read(
      S3BackupConfig.sessionTokenKey,
    );
    if (accessKeyId == null ||
        secretAccessKey == null ||
        accessKeyId.isEmpty ||
        secretAccessKey.isEmpty) {
      return null;
    }
    return S3BackupCredentials(
      accessKeyId: accessKeyId,
      secretAccessKey: secretAccessKey,
      sessionToken: sessionToken?.isEmpty == true ? null : sessionToken,
    );
  }

  Future<void> saveConfig({
    required S3BackupConfig config,
    required S3BackupCredentials credentials,
    bool preserveExistingCredentials = false,
  }) async {
    AppLogger.instance.event(
      LogEvents.backupProviderApiStarted,
      fields: {
        'provider': LogValue.name(CloudProviderType.s3),
        'operation': LogValue.token('save_config'),
      },
    );
    try {
      final resolvedCredentials = await _resolveCredentials(
        credentials,
        preserveExistingCredentials: preserveExistingCredentials,
      );
      // Publish config and credentials with one protected-store replacement.
      // Failure cannot expose new preferences with old or partial credentials.
      await _secureStorage.write(
        _completeConfigKey,
        jsonEncode({
          'config': config.toJson(),
          'credentials': {
            'accessKeyId': resolvedCredentials.accessKeyId.trim(),
            'secretAccessKey': resolvedCredentials.secretAccessKey,
            'sessionToken': resolvedCredentials.sessionToken?.trim(),
          },
        }),
      );
      AppLogger.instance.event(
        LogEvents.backupProviderApiOk,
        fields: {
          'provider': LogValue.name(CloudProviderType.s3),
          'operation': LogValue.token('save_config'),
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupS3ConfigFailed,
        fields: asyncReadFailureFields(error),
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  Future<void> clearConfig() async {
    // Retain a tombstone so a failed legacy cleanup cannot resurrect a target.
    await _secureStorage.write(
      _completeConfigKey,
      jsonEncode({'config': null}),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_configKey);
    await _secureStorage.delete(S3BackupConfig.accessKeyIdKey);
    await _secureStorage.delete(S3BackupConfig.secretAccessKeyKey);
    await _secureStorage.delete(S3BackupConfig.sessionTokenKey);
  }

  Future<void> testConnection({
    S3BackupConfig? config,
    S3BackupCredentials? credentials,
    bool preserveExistingCredentials = false,
  }) async {
    final resolvedCredentials = credentials == null
        ? null
        : await _resolveCredentials(
            credentials,
            preserveExistingCredentials: preserveExistingCredentials,
          );
    await _listObjects(
      maxKeys: 1,
      configOverride: config,
      credentialsOverride: resolvedCredentials,
    );
  }

  @override
  Future<String> uploadBackup({
    required String fileName,
    required Uint8List data,
    void Function(int uploaded, int total)? onProgress,
  }) async {
    final tempDir = await Directory.systemTemp.createTemp('unboundchat_s3_');
    final tempFile = File(p.join(tempDir.path, fileName));
    try {
      await tempFile.writeAsBytes(data);
      return await uploadBackupFile(
        fileName: fileName,
        file: tempFile,
        onProgress: onProgress,
      );
    } finally {
      try {
        await tempDir.delete(recursive: true);
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.backupLocalCleanupDegraded,
          fields: {'provider': LogValue.token('s3')},
          error: error,
          stackTrace: stackTrace,
        );
        // Best-effort temp cleanup.
      }
    }
  }

  @override
  Future<String> uploadBackupFile({
    required String fileName,
    required File file,
    void Function(int uploaded, int total)? onProgress,
  }) {
    return _uploadBackupFile(
      fileName: fileName,
      file: file,
      onProgress: onProgress,
    );
  }

  @override
  Future<String> uploadBackupFileCancellable({
    required String fileName,
    required File file,
    required BackupCancellationToken cancellationToken,
    void Function(int uploaded, int total)? onProgress,
  }) {
    return _uploadBackupFile(
      fileName: fileName,
      file: file,
      cancellationToken: cancellationToken,
      onProgress: onProgress,
    );
  }

  Future<String> _uploadBackupFile({
    required String fileName,
    required File file,
    BackupCancellationToken? cancellationToken,
    void Function(int uploaded, int total)? onProgress,
  }) async {
    final fileSize = await file.length();
    final objectKey = await _objectKeyForFile(fileName);
    final uri = await _uriForObjectKey(objectKey);
    final request = AWSStreamedHttpRequest.put(
      uri,
      body: _trackUpload(file.openRead(), fileSize, onProgress),
      contentLength: fileSize,
      headers: {
        AWSHeaders.host: uri.authority,
        AWSHeaders.contentType: 'application/octet-stream',
        AWSHeaders.contentLength: fileSize.toString(),
      },
    );
    late final _S3ResponseHandle responseHandle;
    try {
      responseHandle = await _sendSigned(
        request,
        cancellationToken: cancellationToken,
      );
    } on BackupException {
      rethrow;
    } catch (error) {
      throw BackupException(
        'S3 upload outcome is unknown',
        BackupErrorType.cloudUploadOutcomeUnknown,
        error,
      );
    }
    final response = responseHandle.response;
    await _releaseMutationResponse(responseHandle);
    if (response.statusCode != 200) {
      throw BackupException(
        'S3 upload failed with status ${response.statusCode}',
        _statusMayHideMutation(response.statusCode)
            ? BackupErrorType.cloudUploadOutcomeUnknown
            : BackupErrorType.cloudUploadFailed,
      );
    }
    onProgress?.call(fileSize, fileSize);
    AppLogger.instance.event(
      LogEvents.backupProviderUploadOk,
      fields: {
        'provider': LogValue.name(CloudProviderType.s3),
        'phase': LogValue.token('file'),
      },
    );
    return objectKey;
  }

  @override
  Future<String> uploadBackupStream({
    required String fileName,
    required Stream<List<int>> dataStream,
    required int fileSize,
    void Function(int uploaded, int total)? onProgress,
  }) async {
    final tempDir = await Directory.systemTemp.createTemp('unboundchat_s3_');
    final tempFile = File(p.join(tempDir.path, fileName));
    var written = 0;
    try {
      final sink = tempFile.openWrite();
      await for (final chunk in dataStream) {
        sink.add(chunk);
        written += chunk.length;
        onProgress?.call(written, fileSize);
      }
      await sink.close();
      return await uploadBackupFile(
        fileName: fileName,
        file: tempFile,
        onProgress: onProgress,
      );
    } finally {
      try {
        await tempDir.delete(recursive: true);
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.backupLocalCleanupDegraded,
          fields: {'provider': LogValue.token('s3')},
          error: error,
          stackTrace: stackTrace,
        );
        // Best-effort temp cleanup.
      }
    }
  }

  @override
  Future<List<CloudBackupInfo>> listBackups() async {
    final backups = <CloudBackupInfo>[];
    String? continuationToken;
    final seenContinuationTokens = <String>{};

    for (var page = 0; page < _maximumListPages; page++) {
      final doc = await _listObjects(continuationToken: continuationToken);
      for (final element in doc.findAllElements('Contents')) {
        final key = element.getElement('Key')?.innerText;
        if (key == null || !key.endsWith(BackupFileService.backupExtension)) {
          continue;
        }
        final size = int.tryParse(element.getElement('Size')?.innerText ?? '');
        final modifiedText = element.getElement('LastModified')?.innerText;
        final modified = modifiedText == null
            ? null
            : DateTime.tryParse(modifiedText)?.toLocal();
        backups.add(
          CloudBackupInfo(
            id: key,
            fileName: p.basename(key),
            createdAt: modified ?? DateTime.now(),
            creationTimeKnown: modified != null,
            fileSize: size ?? 0,
            providerType: CloudProviderType.s3,
          ),
        );
      }

      final truncationState = doc
          .findAllElements('IsTruncated')
          .firstOrNull
          ?.innerText
          .toLowerCase();
      if (truncationState == 'false') {
        backups.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        return backups;
      }
      if (truncationState != 'true') {
        throw const BackupException(
          'S3 backup listing omitted its truncation state',
          BackupErrorType.remoteListOutcomeUnknown,
        );
      }

      final nextToken = doc
          .findAllElements('NextContinuationToken')
          .firstOrNull
          ?.innerText;
      if (nextToken == null ||
          nextToken.isEmpty ||
          !seenContinuationTokens.add(nextToken)) {
        throw const BackupException(
          'S3 backup listing returned an invalid continuation token',
          BackupErrorType.remoteListOutcomeUnknown,
        );
      }
      continuationToken = nextToken;
    }

    throw const BackupException(
      'S3 backup listing exceeded the page bound',
      BackupErrorType.remoteListOutcomeUnknown,
    );
  }

  @override
  Future<Uint8List> downloadBackup({
    required String fileId,
    void Function(int downloaded, int total)? onProgress,
  }) async {
    late final _S3ResponseHandle responseHandle;
    try {
      responseHandle = await _openDownload(fileId);
    } on BackupException {
      rethrow;
    } catch (error) {
      throw BackupException(
        'S3 download outcome is unknown',
        BackupErrorType.cloudDownloadOutcomeUnknown,
        error,
      );
    }
    final response = responseHandle.response;
    if (response.statusCode != 200) {
      await response.close();
      throw BackupException(
        'S3 download failed with status ${response.statusCode}',
        BackupErrorType.cloudDownloadFailed,
      );
    }
    final declaredSize = int.tryParse(
      response.headers[AWSHeaders.contentLength] ?? '',
    );
    try {
      try {
        return await BackupFileService.collectBoundedIngress(
          _boundResponseBody(responseHandle),
          declaredSize: declaredSize,
          maximumSizeBytes: _maximumDownloadSizeBytes,
          onProgress: onProgress,
        );
      } on TimeoutException catch (error) {
        try {
          await responseHandle.cancel();
        } finally {
          throw BackupException(
            'S3 download outcome is unknown',
            BackupErrorType.cloudDownloadOutcomeUnknown,
            error,
          );
        }
      }
    } finally {
      await response.close();
    }
  }

  @override
  Future<Stream<List<int>>> downloadBackupStream({
    required String fileId,
    void Function(int downloaded, int total)? onProgress,
  }) async {
    final handle = await _openDownload(fileId);
    final response = handle.response;
    if (response.statusCode != 200) {
      await response.close();
      throw BackupException(
        'S3 download failed with status ${response.statusCode}',
        BackupErrorType.cloudDownloadFailed,
      );
    }
    final declared = int.tryParse(
      response.headers[AWSHeaders.contentLength] ?? '',
    );
    // Explicit small test bounds apply to both APIs; the production stream
    // uses disk capacity while the byte-returning compatibility API stays capped.
    final maximum =
        _maximumDownloadSizeBytes == BackupFileService.maximumBackupSizeBytes
        ? BackupFileService.maximumDiskBackupSizeBytes
        : _maximumDownloadSizeBytes;
    Stream<List<int>> body() async* {
      var downloaded = 0;
      try {
        if (declared != null && (declared <= 0 || declared > maximum)) {
          throw const BackupException(
            'Remote backup has unsupported size metadata',
            BackupErrorType.cloudDownloadFailed,
          );
        }
        await for (final chunk in _boundResponseBody(handle)) {
          if (chunk.length > maximum - downloaded ||
              declared != null && chunk.length > declared - downloaded) {
            throw const BackupException(
              'Remote backup exceeded the supported ingress size',
              BackupErrorType.cloudDownloadFailed,
            );
          }
          downloaded += chunk.length;
          onProgress?.call(downloaded, declared ?? 0);
          yield chunk;
        }
        if (declared != null && downloaded != declared) {
          throw const BackupException(
            'Remote backup size did not match its metadata',
            BackupErrorType.cloudDownloadFailed,
          );
        }
      } on TimeoutException catch (error) {
        await handle.cancel();
        throw BackupException(
          'S3 download outcome is unknown',
          BackupErrorType.cloudDownloadOutcomeUnknown,
          error,
        );
      } finally {
        await response.close();
      }
    }

    return body();
  }

  Future<_S3ResponseHandle> _openDownload(String fileId) async {
    final override = _downloadResponse;
    if (override != null) {
      return _awaitOperation(_operationFromOverride(override(fileId)));
    }
    final uri = await _uriForObjectKey(fileId);
    return _sendSigned(
      AWSHttpRequest.get(uri, headers: {AWSHeaders.host: uri.authority}),
    );
  }

  @override
  Future<void> deleteBackup(String fileId) async {
    final uri = await _uriForObjectKey(fileId);
    late final _S3ResponseHandle responseHandle;
    try {
      responseHandle = await _sendSigned(
        AWSHttpRequest.delete(uri, headers: {AWSHeaders.host: uri.authority}),
      );
    } on BackupException {
      rethrow;
    } catch (error) {
      throw BackupException(
        'S3 delete outcome is unknown',
        BackupErrorType.remoteDeleteOutcomeUnknown,
        error,
      );
    }
    final response = responseHandle.response;
    await _releaseMutationResponse(responseHandle);
    if (response.statusCode != 204 && response.statusCode != 200) {
      // A 404 means the requested final state already holds, but preserving
      // the existing failure result is intentional in this classification PR.
      throw BackupException(
        'S3 delete failed with status ${response.statusCode}',
        _statusMayHideMutation(response.statusCode)
            ? BackupErrorType.remoteDeleteOutcomeUnknown
            : BackupErrorType.remoteDeleteFailed,
      );
    }
  }

  Future<void> _releaseMutationResponse(_S3ResponseHandle handle) async {
    // PUT and DELETE outcomes are established by their headers. Stop receiving
    // unused bytes on every status without letting cleanup change that outcome.
    // The transport can emit a cancellation error synchronously. Pause before
    // cancelling so that expected abort cannot escape as an unhandled error.
    final body = handle.response.body.listen(null)..pause();
    try {
      await boundedTransportStep(
        Future.wait([
          Future<void>.sync(handle.cancel),
          Future<void>.sync(body.cancel),
          Future<void>.sync(handle.response.close),
        ]),
        within: _transportStallTimeout,
        onTimeout: LogEvents.backupRemoteDisconnectFailed,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.backupAsyncOperationTimedOut
            : LogEvents.backupRemoteDisconnectFailed,
        fields: {
          ...asyncFailureFields(
            error,
            source: 's3_backup_provider',
            operation: 'release_mutation_response',
            category: 'backup',
          ),
          'provider': LogValue.name(CloudProviderType.s3),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<XmlDocument> _listObjects({
    int maxKeys = 1000,
    String? continuationToken,
    S3BackupConfig? configOverride,
    S3BackupCredentials? credentialsOverride,
  }) async {
    final config = await _requireConfig(configOverride);
    final prefix = config.normalizedPrefix;
    final query = <String, String>{
      'list-type': '2',
      'max-keys': maxKeys.toString(),
      if (prefix.isNotEmpty) 'prefix': '$prefix/',
      'continuation-token': ?continuationToken,
    };
    final uri = await _uriForBucket(
      queryParameters: query,
      configOverride: config,
    );
    late final _S3ResponseHandle responseHandle;
    try {
      responseHandle = await _sendSigned(
        AWSHttpRequest.get(uri, headers: {AWSHeaders.host: uri.authority}),
        configOverride: config,
        credentialsOverride: credentialsOverride,
      );
    } on BackupException {
      rethrow;
    } catch (error) {
      throw BackupException(
        'S3 list outcome is unknown',
        BackupErrorType.remoteListOutcomeUnknown,
        error,
      );
    }
    final response = responseHandle.response;
    if (response.statusCode != 200) {
      await response.close();
      throw BackupException(
        'S3 list failed with status ${response.statusCode}',
        BackupErrorType.remoteListFailed,
      );
    }
    try {
      try {
        final body = await utf8.decodeStream(
          _boundResponseBody(responseHandle),
        );
        return XmlDocument.parse(body);
      } on TimeoutException catch (error) {
        try {
          await responseHandle.cancel();
        } finally {
          throw BackupException(
            'S3 list outcome is unknown',
            BackupErrorType.remoteListOutcomeUnknown,
            error,
          );
        }
      }
    } finally {
      await response.close();
    }
  }

  Future<_S3ResponseHandle> _sendSigned(
    AWSBaseHttpRequest request, {
    S3BackupConfig? configOverride,
    S3BackupCredentials? credentialsOverride,
    BackupCancellationToken? cancellationToken,
  }) async {
    final override = _signedResponse;
    if (override != null) {
      return _awaitOperation(
        _operationFromOverride(override(request)),
        cancellationToken: cancellationToken,
      );
    }
    final config = await _requireConfig(configOverride);
    final credentials = await _requireCredentials(credentialsOverride);
    final signer = AWSSigV4Signer(
      credentialsProvider: AWSCredentialsProvider(
        AWSCredentials(
          credentials.accessKeyId,
          credentials.secretAccessKey,
          credentials.sessionToken,
        ),
      ),
    );
    final signed = await signer.sign(
      request,
      credentialScope: AWSCredentialScope(
        region: config.region,
        service: AWSService.s3,
      ),
      serviceConfiguration: _serviceConfiguration,
    );
    return _awaitOperation(signed.send(), cancellationToken: cancellationToken);
  }

  AWSHttpOperation<AWSBaseHttpResponse> _operationFromOverride(
    Object responseOrOperation,
  ) {
    if (responseOrOperation
        case final AWSHttpOperation<AWSBaseHttpResponse> operation) {
      return operation;
    }
    if (responseOrOperation case final AWSBaseHttpResponse response) {
      return AWSHttpOperation(
        CancelableOperation.fromValue(response),
        requestProgress: const Stream.empty(),
        responseProgress: const Stream.empty(),
      );
    }
    if (responseOrOperation
        case final Future<AWSBaseHttpResponse> responseFuture) {
      return AWSHttpOperation(
        CancelableOperation.fromFuture(responseFuture),
        requestProgress: const Stream.empty(),
        responseProgress: const Stream.empty(),
      );
    }
    throw ArgumentError.value(
      responseOrOperation,
      'responseOrOperation',
      'must be an AWS HTTP operation, response, or response future',
    );
  }

  Future<_S3ResponseHandle> _awaitOperation(
    AWSHttpOperation<AWSBaseHttpResponse> operation, {
    BackupCancellationToken? cancellationToken,
  }) async {
    final stall = Completer<AWSBaseHttpResponse>();
    var didStall = false;
    var isAwaiting = true;
    Timer? timer;

    void resetTimer([int? _]) {
      timer?.cancel();
      timer = Timer(_transportStallTimeout, () {
        didStall = true;
        final cancellation = operation.cancel();
        unawaited(
          cancellation
              .then<void>((_) {
                if (!stall.isCompleted) {
                  stall.completeError(_S3TransportStallException());
                }
              })
              .catchError((Object error, StackTrace stackTrace) {
                AppLogger.instance.event(
                  error is TimeoutException
                      ? LogEvents.backupAsyncOperationTimedOut
                      : LogEvents.backupAsyncOperationDegraded,
                  fields: asyncFailureFields(
                    error,
                    source: 's3_backup_provider',
                    operation: 'reset_timer',
                    category: 'backup',
                  ),
                );

                if (!stall.isCompleted) {
                  stall.completeError(_S3TransportStallException(), stackTrace);
                }
              }),
        );
      });
    }

    Future<AWSBaseHttpResponse> cancelWhenRequested(
      BackupCancellationToken token,
    ) async {
      await token.whenCancellationRequested;
      if (!isAwaiting) return operation.response;
      try {
        await operation.cancel();
      } catch (error) {
        throw BackupException(
          'S3 upload cancellation outcome is unknown',
          BackupErrorType.cloudUploadOutcomeUnknown,
          error,
        );
      }
      throw const BackupException(
        'S3 upload cancellation outcome is unknown',
        BackupErrorType.cloudUploadOutcomeUnknown,
      );
    }

    resetTimer();
    final requestProgress = operation.requestProgress.listen(resetTimer);
    final responseProgress = operation.responseProgress.listen(resetTimer);
    try {
      final response = await Future.any([
        operation.response,
        stall.future,
        if (cancellationToken != null) cancelWhenRequested(cancellationToken),
      ]);
      return _S3ResponseHandle(response, operation.cancel);
    } on CancellationException {
      if (didStall) {
        throw _S3TransportStallException();
      }
      rethrow;
    } finally {
      isAwaiting = false;
      timer?.cancel();
      await requestProgress.cancel();
      await responseProgress.cancel();
    }
  }

  Stream<List<int>> _boundResponseBody(_S3ResponseHandle responseHandle) {
    return responseHandle.response.body.timeout(
      _transportStallTimeout,
      onTimeout: (sink) {
        sink
          ..addError(_S3TransportStallException())
          ..close();
      },
    );
  }

  Future<S3BackupConfig> _requireConfig([S3BackupConfig? override]) async {
    final config = override ?? await getConfig();
    if (config == null || !config.isComplete) {
      throw const BackupException(
        'S3 backup is not configured',
        BackupErrorType.cloudAuthFailed,
      );
    }
    final endpoint = _endpointUri(config);
    if (endpoint.scheme == 'http' && !config.allowInsecureHttp) {
      throw const BackupException(
        'S3 endpoint must use HTTPS unless insecure HTTP is enabled',
        BackupErrorType.cloudAuthFailed,
      );
    }
    return config;
  }

  Future<S3BackupCredentials> _requireCredentials([
    S3BackupCredentials? override,
  ]) async {
    final credentials = override ?? await getCredentials();
    if (credentials == null || !credentials.isComplete) {
      throw const BackupException(
        'S3 credentials are not configured',
        BackupErrorType.cloudAuthFailed,
      );
    }
    return credentials;
  }

  Future<String> _objectKeyForFile(String fileName) async {
    final config = await _requireConfig();
    final prefix = config.normalizedPrefix;
    return prefix.isEmpty ? fileName : '$prefix/$fileName';
  }

  Future<Uri> _uriForObjectKey(String objectKey) async {
    final config = await _requireConfig();
    final base = _endpointUri(config);
    final keySegments = objectKey.split('/').where((part) => part.isNotEmpty);
    final baseSegments = base.pathSegments.where((part) => part.isNotEmpty);
    final pathSegments = config.pathStyle
        ? [...baseSegments, config.bucket, ...keySegments]
        : [...baseSegments, ...keySegments];
    return base.replace(
      host: config.pathStyle ? base.host : '${config.bucket}.${base.host}',
      pathSegments: pathSegments,
      queryParameters: null,
    );
  }

  Future<Uri> _uriForBucket({
    Map<String, String>? queryParameters,
    S3BackupConfig? configOverride,
  }) async {
    final config = await _requireConfig(configOverride);
    final base = _endpointUri(config);
    final baseSegments = base.pathSegments.where((part) => part.isNotEmpty);
    return base.replace(
      host: config.pathStyle ? base.host : '${config.bucket}.${base.host}',
      pathSegments: config.pathStyle
          ? [...baseSegments, config.bucket]
          : baseSegments,
      queryParameters: queryParameters,
    );
  }

  Future<S3BackupCredentials> _resolveCredentials(
    S3BackupCredentials incoming, {
    required bool preserveExistingCredentials,
  }) async {
    if (!preserveExistingCredentials) return incoming;
    final existing = await getCredentials();
    return S3BackupCredentials(
      accessKeyId: incoming.accessKeyId.trim().isNotEmpty
          ? incoming.accessKeyId
          : existing?.accessKeyId ?? '',
      secretAccessKey: incoming.secretAccessKey.isNotEmpty
          ? incoming.secretAccessKey
          : existing?.secretAccessKey ?? '',
      sessionToken: incoming.sessionToken?.trim().isNotEmpty == true
          ? incoming.sessionToken
          : existing?.sessionToken,
    );
  }

  Uri _endpointUri(S3BackupConfig config) {
    final raw = config.endpoint.trim();
    final withScheme = raw.contains('://') ? raw : 'https://$raw';
    final uri = Uri.parse(withScheme);
    if (uri.host.isEmpty) {
      throw const BackupException(
        'S3 endpoint is invalid',
        BackupErrorType.cloudAuthFailed,
      );
    }
    return uri;
  }

  Stream<List<int>> _trackUpload(
    Stream<List<int>> input,
    int total,
    void Function(int uploaded, int total)? onProgress,
  ) async* {
    var uploaded = 0;
    await for (final chunk in input) {
      uploaded += chunk.length;
      onProgress?.call(uploaded, total);
      yield chunk;
    }
  }

  bool _statusMayHideMutation(int statusCode) =>
      statusCode == 408 || (statusCode >= 500 && statusCode < 600);

  String _sanitizeError(Object error) {
    if (error is BackupException) return error.message;
    return 'S3 backup failed: ${error.runtimeType}';
  }
}

final class _S3ResponseHandle {
  const _S3ResponseHandle(this.response, this.cancel);

  final AWSBaseHttpResponse response;
  final Future<void> Function() cancel;
}

final class _S3TransportStallException extends TimeoutException {
  _S3TransportStallException() : super('S3 transport stalled');
}
