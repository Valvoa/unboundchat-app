// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/local_data/local_data_identity.dart';

import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../storage/secure_storage_service.dart';
import '../backup_file_service.dart';
import '../backup_models.dart';
import '../backup_partial_files.dart';
import 'cloud_provider.dart';
import 'transport_stall.dart';

/// Cloud-backup provider that stores encrypted backup files on an SMB share.
class NetworkShareBackupProvider extends BaseCloudProvider {
  NetworkShareBackupProvider({
    SecureStorageService? secureStorage,
    @visibleForTesting
    Future<Smb2Pool> Function({
          required String host,
          required String share,
          required String? user,
          required String? password,
          required String? domain,
          required int workers,
          required int timeoutSeconds,
          required bool signing,
          required bool seal,
          required Smb2Version version,
        })
        connect =
        Smb2Pool.connect,
    @visibleForTesting
    Duration transportStallTimeout = backupTransportStallTimeout,
    @visibleForTesting
    Future<Smb2Pool> Function(NetworkShareBackupConfig)? poolFactory,
    @visibleForTesting
    Future<Stream<List<int>>> Function(
      String fileId,
      void Function(int downloaded, int total)? onProgress,
    )?
    downloadStream,
    @visibleForTesting
    int maximumDownloadSizeBytes = BackupFileService.maximumBackupSizeBytes,
  }) : _secureStorage = secureStorage ?? SecureStorageService(),
       _downloadStream = downloadStream,
       _maximumDownloadSizeBytes = maximumDownloadSizeBytes,
       _transportStallTimeout = transportStallTimeout,
       _poolFactory = poolFactory,
       _connectPool = connect {
    if (transportStallTimeout <= Duration.zero) {
      throw ArgumentError.value(
        transportStallTimeout,
        'transportStallTimeout',
        'must be positive',
      );
    }
  }

  final Future<Smb2Pool> Function({
    required String host,
    required String share,
    required String? user,
    required String? password,
    required String? domain,
    required int workers,
    required int timeoutSeconds,
    required bool signing,
    required bool seal,
    required Smb2Version version,
  })
  _connectPool;
  final Duration _transportStallTimeout;
  final Future<Smb2Pool> Function(NetworkShareBackupConfig)? _poolFactory;

  Future<T> _step<T>(
    Future<T> operation, {
    BackupErrorType outcome = BackupErrorType.remoteListOutcomeUnknown,
  }) => classifiedTransportStep(
    operation,
    within: _transportStallTimeout,
    outcome: outcome,
  );

  Future<void> _disconnect(Smb2Pool pool) async {
    try {
      await boundedTransportStep(
        pool.disconnect(),
        within: _transportStallTimeout,
        onTimeout: LogEvents.backupRemoteDisconnectFailed,
      );
    } catch (error, stackTrace) {
      // Cleanup must not replace a confirmed result or the original error.
      AppLogger.instance.event(
        LogEvents.backupRemoteDisconnectFailed,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  final SecureStorageService _secureStorage;
  final Future<Stream<List<int>>> Function(
    String fileId,
    void Function(int downloaded, int total)? onProgress,
  )?
  _downloadStream;
  final int _maximumDownloadSizeBytes;
  String get _configKey => localDataPreferenceKey(
    _secureStorage.localDataIdentity,
    NetworkShareBackupConfig.prefsKey,
  );

  @override
  CloudProviderType get type => CloudProviderType.networkShare;

  @override
  String get displayName => 'Network Share';

  @override
  String get iconAsset => 'assets/icons/folder.png';

  @override
  Future<bool> isAuthenticated() async {
    final config = await getConfig();
    return config?.isComplete == true;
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
    return CloudUserInfo(displayName: '\\\\${config.host}\\${config.share}');
  }

  @override
  Future<StorageQuota?> getStorageQuota() async {
    return _withPool((pool, config) async {
      final path = config.normalizedRemotePath;
      final stat = await _step(
        pool.statvfs(path),
        outcome: BackupErrorType.storageQuotaOutcomeUnknown,
      );
      return StorageQuota(
        usedBytes: stat.totalSize - stat.availableSize,
        totalBytes: stat.totalSize,
      );
    }, outcome: BackupErrorType.storageQuotaOutcomeUnknown);
  }

  static const _completeConfigKey = 'networkShare_backup_complete_config_v1';

  Future<Map<String, dynamic>?> _readCompleteConfig() async {
    final raw = await _secureStorage.read(_completeConfigKey);
    return raw == null ? null : jsonDecode(raw) as Map<String, dynamic>;
  }

  Future<NetworkShareBackupConfig?> getConfig() async {
    final complete = await _readCompleteConfig();
    if (complete != null) {
      final config = complete['config'] as Map<String, dynamic>?;
      return config == null ? null : NetworkShareBackupConfig.fromJson(config);
    }
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_configKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      return NetworkShareBackupConfig.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupProviderConfigDegraded,
        fields: {'provider': LogValue.name(CloudProviderType.networkShare)},
        error: e,
      );
      return null;
    }
  }

  Future<NetworkShareCredentials> getCredentials() async {
    final complete = await _readCompleteConfig();
    if (complete != null) {
      final values = complete['credentials'] as Map<String, dynamic>?;
      return NetworkShareCredentials(
        domain: values?['domain'] as String?,
        username: values?['username'] as String?,
        password: values?['password'] as String?,
      );
    }
    return NetworkShareCredentials(
      domain: await _secureStorage.read(NetworkShareBackupConfig.domainKey),
      username: await _secureStorage.read(NetworkShareBackupConfig.usernameKey),
      password: await _secureStorage.read(NetworkShareBackupConfig.passwordKey),
    );
  }

  Future<void> saveConfig({
    required NetworkShareBackupConfig config,
    required NetworkShareCredentials credentials,
    bool preserveExistingCredentials = false,
  }) async {
    AppLogger.instance.event(
      LogEvents.backupProviderApiStarted,
      fields: {
        'provider': LogValue.name(CloudProviderType.networkShare),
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
            'domain': resolvedCredentials.domain?.trim(),
            'username': resolvedCredentials.username?.trim(),
            'password': resolvedCredentials.password,
          },
        }),
      );
      AppLogger.instance.event(
        LogEvents.backupProviderApiOk,
        fields: {
          'provider': LogValue.name(CloudProviderType.networkShare),
          'operation': LogValue.token('save_config'),
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupNetworkShareConfigFailed,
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
    await _secureStorage.delete(NetworkShareBackupConfig.domainKey);
    await _secureStorage.delete(NetworkShareBackupConfig.usernameKey);
    await _secureStorage.delete(NetworkShareBackupConfig.passwordKey);
  }

  Future<void> testConnection({
    NetworkShareBackupConfig? config,
    NetworkShareCredentials? credentials,
    bool preserveExistingCredentials = false,
  }) async {
    final resolvedCredentials = credentials == null
        ? null
        : await _resolveCredentials(
            credentials,
            preserveExistingCredentials: preserveExistingCredentials,
          );
    await _withPool(
      (pool, config) async {
        await _ensureRemoteDirectory(pool, config.normalizedRemotePath);
        await _step(pool.listDirectory(config.normalizedRemotePath));
      },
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
    return _withUploadPool((pool, config) async {
      final remotePath = await _publishUpload(
        pool,
        config,
        fileName,
        data.length,
        (temporaryPath) => BackupStallGuard(
          backupBlockStallTimeout(data.length, _transportStallTimeout),
        ).run(pool.writeFile(temporaryPath, data)),
      );
      onProgress?.call(data.length, data.length);
      AppLogger.instance.event(
        LogEvents.backupProviderUploadOk,
        fields: {
          'provider': LogValue.name(CloudProviderType.networkShare),
          'phase': LogValue.token('buffered'),
        },
      );
      return remotePath;
    });
  }

  @override
  Future<String> uploadBackupFile({
    required String fileName,
    required File file,
    void Function(int uploaded, int total)? onProgress,
  }) async {
    final fileSize = await classifiedTransportStep(
      file.length(),
      within: _transportStallTimeout,
      outcome: BackupErrorType.cloudUploadOutcomeUnknown,
    );
    return _withUploadPool((pool, config) async {
      final guard = BackupStallGuard(_transportStallTimeout);
      final remotePath = await _publishUpload(
        pool,
        config,
        fileName,
        fileSize,
        (temporaryPath) => guard.run(
          pool.streamWrite(
            temporaryPath,
            _trackStream(file.openRead(), fileSize, onProgress, guard.touch),
          ),
        ),
      );
      onProgress?.call(fileSize, fileSize);
      AppLogger.instance.event(
        LogEvents.backupProviderUploadOk,
        fields: {
          'provider': LogValue.name(CloudProviderType.networkShare),
          'phase': LogValue.token('file'),
        },
      );
      return remotePath;
    });
  }

  @override
  Future<String> uploadBackupStream({
    required String fileName,
    required Stream<List<int>> dataStream,
    required int fileSize,
    void Function(int uploaded, int total)? onProgress,
  }) async {
    return _withUploadPool((pool, config) async {
      final guard = BackupStallGuard(_transportStallTimeout);
      final remotePath = await _publishUpload(
        pool,
        config,
        fileName,
        fileSize,
        (temporaryPath) => guard.run(
          pool.streamWrite(
            temporaryPath,
            _trackStream(dataStream, fileSize, onProgress, guard.touch),
          ),
        ),
      );
      onProgress?.call(fileSize, fileSize);
      AppLogger.instance.event(
        LogEvents.backupProviderUploadOk,
        fields: {
          'provider': LogValue.name(CloudProviderType.networkShare),
          'phase': LogValue.token('stream'),
        },
      );
      return remotePath;
    });
  }

  Future<String> _publishUpload(
    Smb2Pool pool,
    NetworkShareBackupConfig config,
    String fileName,
    int expectedSize,
    Future<void> Function(String) write,
  ) async {
    await _ensureRemoteDirectory(
      pool,
      config.normalizedRemotePath,
      outcome: BackupErrorType.cloudUploadOutcomeUnknown,
    );
    await _cleanupStalePartials(pool, config.normalizedRemotePath);
    final remotePath = _join(config.normalizedRemotePath, fileName);
    final temporaryPath = BackupPartialFiles.nameFor(remotePath);
    var published = false;
    try {
      await _executeIssuedWrite(() async {
        await write(temporaryPath);
        final stat = await _step(
          pool.stat(temporaryPath),
          outcome: BackupErrorType.cloudUploadOutcomeUnknown,
        );
        if (!stat.isFile || stat.size != expectedSize) {
          throw const BackupException(
            'Network share upload size did not match its source',
            BackupErrorType.cloudUploadFailed,
          );
        }
        // One server rename publishes complete bytes. Never unlink the previous
        // backup: servers refusing replacement must leave it intact. A lost
        // rename reply remains UNKNOWN and is resolved by normal reconciliation.
        await _step(
          pool.rename(temporaryPath, remotePath),
          outcome: BackupErrorType.cloudUploadOutcomeUnknown,
        );
        published = true;
      });
      return remotePath;
    } finally {
      if (!published) {
        try {
          await _step(
            pool.deleteFile(temporaryPath),
            outcome: BackupErrorType.remoteDeleteOutcomeUnknown,
          );
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.backupRetentionDegraded,
            fields: {
              'provider': LogValue.name(CloudProviderType.networkShare),
              'reason': LogValue.token('upload_partial'),
            },
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    }
  }

  Future<void> _cleanupStalePartials(Smb2Pool pool, String directory) async {
    var removed = 0;
    final now = DateTime.now();
    try {
      final entries = await _step(pool.listDirectory(directory));
      for (final entry in entries) {
        if (!entry.isFile ||
            !BackupPartialFiles.isOwned(entry.name) ||
            !BackupPartialFiles.isStale(entry.stat.modified, now)) {
          continue;
        }
        try {
          await _step(
            pool.deleteFile(_join(directory, entry.name)),
            outcome: BackupErrorType.remoteDeleteOutcomeUnknown,
          );
          removed++;
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.backupRetentionDegraded,
            fields: {
              'provider': LogValue.name(CloudProviderType.networkShare),
              'reason': LogValue.token('stale_partial'),
            },
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupRetentionDegraded,
        fields: {
          'provider': LogValue.name(CloudProviderType.networkShare),
          'reason': LogValue.token('stale_partial'),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
    BackupPartialFiles.logRemoved(removed, provider: 'network_share');
  }

  @override
  Future<List<CloudBackupInfo>> listBackups() async {
    return _withPool((pool, config) async {
      await _ensureRemoteDirectory(pool, config.normalizedRemotePath);
      final entries = await _step(
        pool.listDirectory(config.normalizedRemotePath),
      );
      final backups = <CloudBackupInfo>[];
      for (final entry in entries) {
        if (!entry.isFile ||
            !entry.name.endsWith(BackupFileService.backupExtension)) {
          continue;
        }
        backups.add(
          CloudBackupInfo(
            id: _join(config.normalizedRemotePath, entry.name),
            fileName: entry.name,
            createdAt: entry.stat.modified.toLocal(),
            fileSize: entry.size,
            providerType: CloudProviderType.networkShare,
          ),
        );
      }
      backups.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return backups;
    });
  }

  @override
  Future<Uint8List> downloadBackup({
    required String fileId,
    void Function(int downloaded, int total)? onProgress,
  }) async {
    try {
      final override = _downloadStream;
      if (override != null) {
        return await BackupFileService.collectBoundedIngress(
          stallBoundedBytes(
            await _step(
              override(fileId, onProgress),
              outcome: BackupErrorType.cloudDownloadOutcomeUnknown,
            ),
            _transportStallTimeout,
          ),
          maximumSizeBytes: _maximumDownloadSizeBytes,
          onProgress: onProgress,
        );
      }
      return await _withPool((pool, _) async {
        return BackupFileService.collectBoundedIngress(
          stallBoundedBytes(
            pool.streamFile(_normalize(fileId), onProgress: onProgress),
            _transportStallTimeout,
          ),
          maximumSizeBytes: _maximumDownloadSizeBytes,
        );
      }, outcome: BackupErrorType.cloudDownloadOutcomeUnknown);
    } on TimeoutException catch (error) {
      throw BackupException(
        'Network share download outcome is unknown',
        BackupErrorType.cloudDownloadOutcomeUnknown,
        error,
      );
    } on Smb2Exception catch (error) {
      throw _classifySmbError(
        error,
        BackupErrorType.cloudDownloadOutcomeUnknown,
      );
    }
  }

  @override
  Future<Stream<List<int>>> downloadBackupStream({
    required String fileId,
    void Function(int downloaded, int total)? onProgress,
  }) async {
    final override = _downloadStream;
    if (override != null) {
      return stallBoundedBytes(
        await _step(
          override(fileId, onProgress),
          outcome: BackupErrorType.cloudDownloadOutcomeUnknown,
        ),
        _transportStallTimeout,
      );
    }
    late final Smb2Pool pool;
    try {
      pool = await _connect(
        outcome: BackupErrorType.cloudDownloadOutcomeUnknown,
      );
    } on Smb2Exception catch (error) {
      throw _classifySmbError(
        error,
        BackupErrorType.cloudDownloadOutcomeUnknown,
      );
    }
    try {
      return _disconnectingStream(
        pool,
        pool.streamFile(_normalize(fileId), onProgress: onProgress),
      );
    } on Smb2Exception catch (error) {
      await _disconnect(pool);
      throw _classifySmbError(
        error,
        BackupErrorType.cloudDownloadOutcomeUnknown,
      );
    }
  }

  @override
  Future<void> deleteBackup(String fileId) async {
    await _withPool(
      (pool, _) => _step(
        pool.deleteFile(_normalize(fileId)),
        outcome: BackupErrorType.remoteDeleteOutcomeUnknown,
      ),
      outcome: BackupErrorType.remoteDeleteOutcomeUnknown,
    );
  }

  Future<T> _withPool<T>(
    Future<T> Function(Smb2Pool pool, NetworkShareBackupConfig config) body, {
    BackupErrorType outcome = BackupErrorType.remoteListOutcomeUnknown,
    NetworkShareBackupConfig? configOverride,
    NetworkShareCredentials? credentialsOverride,
  }) async {
    Smb2Pool? pool;
    try {
      final config = await _requireConfig(configOverride);
      pool = await _connectWithConfig(
        config,
        credentialsOverride: credentialsOverride,
        outcome: outcome,
      );
      return await body(pool, config);
    } on TimeoutException catch (error) {
      throw BackupException(
        'Network share transport outcome is unknown',
        outcome,
        error,
      );
    } on Smb2Exception catch (error) {
      throw _classifySmbError(error, outcome);
    } finally {
      if (pool != null) await _disconnect(pool);
    }
  }

  BackupException _classifySmbError(
    Smb2Exception error,
    BackupErrorType uncertainOutcome,
  ) {
    final type = switch (error.type) {
      Smb2ErrorType.auth => BackupErrorType.cloudAuthFailed,
      Smb2ErrorType.accessDenied => BackupErrorType.fileAccessDenied,
      Smb2ErrorType.diskFull => BackupErrorType.insufficientStorage,
      Smb2ErrorType.fileNotFound ||
      Smb2ErrorType.notADirectory ||
      Smb2ErrorType.invalidParam => switch (uncertainOutcome) {
        BackupErrorType.remoteDeleteOutcomeUnknown =>
          BackupErrorType.remoteDeleteFailed,
        BackupErrorType.cloudDownloadOutcomeUnknown =>
          BackupErrorType.cloudDownloadFailed,
        _ => BackupErrorType.remoteListFailed,
      },
      _ => uncertainOutcome,
    };
    return BackupException('Network share operation failed', type, error);
  }

  Future<T> _withUploadPool<T>(
    Future<T> Function(Smb2Pool pool, NetworkShareBackupConfig config) body,
  ) async {
    final config = await _requireConfig();
    late final Smb2Pool pool;
    try {
      pool = await _connectWithConfig(
        config,
        outcome: BackupErrorType.cloudUploadOutcomeUnknown,
      );
    } on TimeoutException catch (error) {
      throw BackupException(
        'Network share connection outcome is unknown',
        BackupErrorType.cloudUploadOutcomeUnknown,
        error,
      );
    } on BackupException {
      rethrow;
    } catch (error) {
      throw BackupException(
        'Network share upload failed before write dispatch',
        BackupErrorType.cloudUploadFailed,
        error,
      );
    }
    try {
      return await body(pool, config);
    } on TimeoutException catch (error) {
      throw BackupException(
        'Network share upload outcome is unknown',
        BackupErrorType.cloudUploadOutcomeUnknown,
        error,
      );
    } finally {
      await _disconnect(pool);
    }
  }

  static Future<T> _executeIssuedWrite<T>(
    Future<T> Function() operation,
  ) async {
    try {
      return await operation();
    } on BackupException {
      rethrow;
    } catch (error) {
      throw BackupException(
        'Network share upload outcome is unknown after write dispatch',
        BackupErrorType.cloudUploadOutcomeUnknown,
        error,
      );
    }
  }

  @visibleForTesting
  static Future<T> classifyIssuedWriteForTesting<T>(
    Future<T> Function() operation,
  ) => _executeIssuedWrite(operation);

  Future<Smb2Pool> _connect({required BackupErrorType outcome}) async {
    return _connectWithConfig(await _requireConfig(), outcome: outcome);
  }

  Future<Smb2Pool> _connectWithConfig(
    NetworkShareBackupConfig config, {
    NetworkShareCredentials? credentialsOverride,
    BackupErrorType outcome = BackupErrorType.remoteListOutcomeUnknown,
  }) async {
    final factory = _poolFactory;
    if (factory != null) {
      return _ownConnection(factory(config), outcome: outcome);
    }
    final credentials = credentialsOverride ?? await getCredentials();
    return _ownConnection(
      _connectPool(
        host: config.host.trim(),
        share: config.share.trim(),
        user: _blankToNull(credentials.username),
        password: _emptyToNull(credentials.password),
        domain: _blankToNull(credentials.domain),
        workers: 2,
        timeoutSeconds: 30,
        signing: config.requireSigning,
        seal: config.requireEncryption,
        version: config.requireEncryption ? Smb2Version.any3 : Smb2Version.any,
      ),
      outcome: outcome,
    );
  }

  Future<Smb2Pool> _ownConnection(
    Future<Smb2Pool> connection, {
    required BackupErrorType outcome,
  }) async {
    var abandoned = false;
    final ownedConnection = connection.then((pool) async {
      // A deadline cannot cancel worker creation. Retain ownership until a
      // late success can be disconnected, without revising the UNKNOWN result.
      if (abandoned) await _disconnect(pool);
      return pool;
    });
    try {
      return await _step(ownedConnection, outcome: outcome);
    } finally {
      abandoned = true;
    }
  }

  Future<NetworkShareBackupConfig> _requireConfig([
    NetworkShareBackupConfig? override,
  ]) async {
    final config = override ?? await getConfig();
    if (config == null || !config.isComplete) {
      throw const BackupException(
        'Network share backup is not configured',
        BackupErrorType.cloudAuthFailed,
      );
    }
    return config;
  }

  Future<void> _ensureRemoteDirectory(
    Smb2Pool pool,
    String path, {
    BackupErrorType outcome = BackupErrorType.remoteListOutcomeUnknown,
  }) async {
    if (path.isEmpty) return;
    var current = '';
    for (final segment in path.split('/')) {
      if (segment.isEmpty) continue;
      current = current.isEmpty ? segment : '$current/$segment';
      try {
        await _step(pool.mkdir(current), outcome: outcome);
      } on Smb2Exception catch (e) {
        if (e.type != Smb2ErrorType.alreadyExists) rethrow;
      }
    }
  }

  Future<NetworkShareCredentials> _resolveCredentials(
    NetworkShareCredentials incoming, {
    required bool preserveExistingCredentials,
  }) async {
    if (!preserveExistingCredentials) return incoming;
    final existing = await getCredentials();
    return NetworkShareCredentials(
      domain: _preferIncoming(incoming.domain, existing.domain),
      username: _preferIncoming(incoming.username, existing.username),
      password: _emptyToNull(incoming.password) ?? existing.password,
    );
  }

  String? _preferIncoming(String? incoming, String? existing) {
    final normalized = incoming?.trim();
    if (normalized != null && normalized.isNotEmpty) return normalized;
    return existing;
  }

  Stream<Uint8List> _trackStream(
    Stream<List<int>> input,
    int total,
    void Function(int uploaded, int total)? onProgress,
    void Function({int bytes}) touch,
  ) async* {
    var uploaded = 0;
    await for (final chunk in input) {
      if (chunk.isNotEmpty) touch(bytes: chunk.length);
      uploaded += chunk.length;
      onProgress?.call(uploaded, total);
      yield chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
    }
  }

  String _join(String directory, String fileName) {
    final normalized = _normalize(directory);
    return normalized.isEmpty ? fileName : '$normalized/$fileName';
  }

  String _normalize(String path) => path
      .trim()
      .replaceAll('\\', '/')
      .split('/')
      .where((part) => part.isNotEmpty)
      .join('/');

  String? _emptyToNull(String? value) =>
      value == null || value.isEmpty ? null : value;

  String? _blankToNull(String? value) {
    if (value == null || value.trim().isEmpty) return null;
    return value.trim();
  }

  String _sanitizeError(Object error) {
    if (error is BackupException) return error.message;
    if (error is Smb2Exception) return error.message;
    return 'Network share backup failed: ${error.runtimeType}';
  }

  Stream<List<int>> _disconnectingStream(
    Smb2Pool pool,
    Stream<Uint8List> source,
  ) async* {
    try {
      yield* stallBoundedBytes(source, _transportStallTimeout);
    } on TimeoutException catch (error) {
      throw BackupException(
        'Network share download outcome is unknown',
        BackupErrorType.cloudDownloadOutcomeUnknown,
        error,
      );
    } on Smb2Exception catch (error) {
      throw _classifySmbError(
        error,
        BackupErrorType.cloudDownloadOutcomeUnknown,
      );
    } finally {
      await _disconnect(pool);
    }
  }
}
