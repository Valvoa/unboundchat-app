// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show QueryRow, Variable;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../core/config/theme_preference_format.dart';
import '../../core/async/bounded.dart';
import '../../core/database/database.dart';
import '../../core/database/message_portability.dart';
import '../../core/database/database_provider.dart';
import '../../core/database/restore_open_guard.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/utils/app_directories.dart';
import '../../core/utils/attachment_storage_path.dart';
import '../../features/hermes/drift_hermes_messenger_repository.dart';
import '../../features/hermes/hermes_media.dart';
import '../../features/hermes/hermes_messenger_provider.dart';
import '../../features/workspace/data/workspace_storage_paths.dart';
import '../hermes/hermes_media_vault.dart';
import '../analytics/engagement_analytics_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../retention/restored_chats_hold.dart';
import '../storage/desktop_preferences.dart';
import '../storage/secure_storage_service.dart';
import '../storage/secure_storage_provider.dart';
import '../sync/sync_providers.dart';
import '../sync/sync_auth_service.dart';
import 'backup_encryption_service.dart';
import 'backup_file_service.dart';
import 'backup_models.dart';
import 'backup_blob.dart';
import 'backup_legacy_attachment_plan.dart';
import 'backup_restore_attachment_preflight.dart';
import 'backup_storage_capacity.dart';
import 'backup_media_stream_codec.dart';
import 'backup_workspace_inventory.dart';
import 'backup_job_context.dart';
import 'backup_job_engine.dart';
import 'backup_run_ledger.dart';
import 'cloud_providers/cloud_provider.dart';
import 'cloud_providers/google_drive_provider.dart';
import 'cloud_providers/local_file_provider.dart';
import 'cloud_providers/network_share_provider.dart';
import 'cloud_providers/s3_backup_provider.dart';
import '../security/app_lock_service.dart';

export 'backup_job_context.dart' show BackupPreferenceStore;

part 'backup_service_restore_transaction.dart';
part 'backup_service_restore_payload.dart';
part 'backup_service_restore_portability.dart';
part 'backup_service_workspace_restore.dart';
part 'backup_service_source_staging.dart';
part 'backup_service_database_install.dart';
part 'backup_service_older_restore.dart';

class _SharedPreferencesBackupStore implements BackupPreferenceStore {
  const _SharedPreferencesBackupStore(this._preferences);

  final SharedPreferences _preferences;

  @override
  Object? get(String key) => _preferences.get(key);

  @override
  Future<bool> remove(String key) =>
      DesktopPreferences.restore(() => _preferences.remove(key));

  @override
  Future<bool> setBool(String key, bool value) =>
      DesktopPreferences.restore(() => _preferences.setBool(key, value));

  @override
  Future<bool> setDouble(String key, double value) =>
      DesktopPreferences.restore(() => _preferences.setDouble(key, value));

  @override
  Future<bool> setInt(String key, int value) =>
      DesktopPreferences.restore(() => _preferences.setInt(key, value));

  @override
  Future<bool> setString(String key, String value) =>
      DesktopPreferences.restore(() => _preferences.setString(key, value));

  @override
  Future<bool> setStringList(String key, List<String> value) =>
      DesktopPreferences.restore(() => _preferences.setStringList(key, value));
}

enum BackupRestoreCrashPoint {
  portableRollbackRequested,
  portableCanonicalRemoved,
  portableSidecarsRestored,
  portableOriginalRestored,
  portableRolledBack,
  portableSanitizing,
  portableBeforeCommit,
  portableCommitted,
  portableCheckpointed,
  portableClosed,
  portableSanitized,
  mediaOldPreserving,
  mediaOldPreserved,
  mediaCandidateActivating,
  mediaCandidateActive,
  mediaRollbackRequested,
  mediaRollbackComplete,
  mediaCommitted,
  prepared,
  assetsActivated,
  preferencesApplied,
  apiKeysApplied,
  databaseInstalled,
}

final class _BackupRestoreCrashInterruption implements Exception {
  const _BackupRestoreCrashInterruption(this.cause);

  final Object cause;
}

/// Public account-bound facade for backup and restore.
///
/// [BackupJobEngine] owns capture, upload and reconciliation. This facade binds
/// its dependencies and retains virtual calls used by composite operations.
/// Restore transaction and installation helpers stay in this library's parts.
/// See `docs/backup_encryption.md` for the encryption envelope.
class BackupService {
  late final BackupRunLedger _manualRunLedger = BackupRunLedger();

  /// Manual backups share the per-account run lock with scheduled runs, so
  /// the two never archive the same account at once.
  Future<T> _withManualRun<T>(Future<T> Function() action) => _manualRunLedger
      .runManualExclusive(_secureStorage.localDataIdentity, action);

  static const unknownUploadReconciliationKeyPrefix =
      'backup_upload_reconciliation_v1';

  final Ref _ref;
  final BackupEncryptionService _encryptionService;
  final BackupFileService _fileService;
  final SecureStorageService _secureStorage;
  final LocalFileProvider _localFileProvider;
  final BackupPreferenceStore? _preferenceStore;
  final void Function(BackupRestoreCrashPoint)? _afterRestoreCrashPoint;
  final Future<void> Function(Directory)? _temporaryDirectoryDeleter;

  // Cloud providers
  GoogleDriveProvider? _googleDriveProvider;
  S3BackupProvider? _s3BackupProvider;
  NetworkShareBackupProvider? _networkShareProvider;
  static int _nextOperationToken = 0;
  // Same-isolate reentrancy guard. Cross-isolate backup admission is separate.
  static final Map<LocalDataIdentity, _RestoreStageOwner>
  _liveRestoreStageOwners = {};

  /// The first stage path of the restore this process journaled last. While it
  /// matches the journal, no rebuild or rollback touches the reporting answer.
  static final Map<LocalDataIdentity, String> _liveReportingRestores = {};
  static final Object _restoreRecoveryZoneKey = Object();

  /// Moves native reminder effects outside this restore's rollback boundary.
  /// Ordinary startup/account rebuilds retain their fail-closed reconciliation.
  static bool deferRestoreTaskReminders(Future<void> Function() reconcile) {
    final owner = Zone.current[_restoreRecoveryZoneKey] as _RestoreStageOwner?;
    if (owner == null || !owner.controlledRecovery) return false;
    owner.reconcileTaskReminders = reconcile;
    return true;
  }

  static final Object _recoveryRunZoneKey = Object();
  static final Map<LocalDataIdentity, _RestoreRecoveryRun>
  _restoreRecoveryRuns = {};

  // Preferences included in portable backups. Restore uses the same key and
  // value-type schema so archive-controlled data cannot alter unrelated state
  // or install a value that its consumer cannot read. App-lock state and the
  // analytics identity belong to the destination device and never travel.
  // Live helper/search values travel without sync cursors;
  // obsolete title keys remain readable for compatibility with old archives.
  static const _stringPreferenceKeys = <String>{
    'helper_chat_naming_model_key',
    'helper_transcription_model_key',
    'helper_playback_model_key',
    'web_search_settings_v1',
    ThemePreferenceFormat.key,
    'app_locale',
    'model_settings_v1',
    'window_state',
    'last_model_id',
    'last_provider_id',
    'title_generation_model',
    'scheduled_backup_settings',
    'last_backup_info',
    'last_backup_timestamp',
  };
  static const _integerPreferenceKeys = <String>{
    'theme_seed_color',
    'theme_mode',
  };
  static const _booleanPreferenceKeys = <String>{
    'helper_chat_naming_enabled',
    'helper_transcription_enabled',
    'helper_playback_enabled',
    ThemePreferenceFormat.legacyMarker,
    'theme_use_dynamic_color',
    'analytics_enabled',
    'title_generation_enabled',
    'backup_encryption_enabled',
  };
  static const _preferenceKeys = <String>{
    ..._stringPreferenceKeys,
    ..._integerPreferenceKeys,
    ..._booleanPreferenceKeys,
  };

  /// The chat cleanup rule of older archives. It is accepted but never applied:
  /// a restore must not decide what this device deletes. Recovery reads the keys
  /// in the journal of an older app version, which still applied them.
  static const _ignoredPreferenceKeys = <String>{
    'chat_retention_policy',
    'chat_retention_period',
    'chat_retention_enabled',
    'chat_retention_exclude_bookmarked',
  };
  static const _legacyDeviceAppLockStringPreferenceKeys = <String>{
    'app_lock_pin_hash',
  };
  static const _legacyDeviceAppLockIntegerPreferenceKeys = <String>{
    'app_lock_mode',
    'app_lock_pin_length',
    'app_lock_delay',
  };
  static const _legacyDeviceAppLockBooleanPreferenceKeys = <String>{
    'app_lock_on_background',
  };
  static const _legacyDeviceAppLockPreferenceKeys = <String>{
    ..._legacyDeviceAppLockStringPreferenceKeys,
    ..._legacyDeviceAppLockIntegerPreferenceKeys,
    ..._legacyDeviceAppLockBooleanPreferenceKeys,
  };
  static const _accountPreferenceKeys = <String>{
    'helper_chat_naming_model_key',
    'helper_transcription_model_key',
    'helper_playback_model_key',
    'web_search_settings_v1',
    'helper_chat_naming_enabled',
    'helper_transcription_enabled',
    'helper_playback_enabled',
    'model_settings_v1',
    'last_model_id',
    'last_provider_id',
    'title_generation_model',
    'title_generation_enabled',
    'scheduled_backup_settings',
    'last_backup_info',
    'last_backup_timestamp',
    'backup_encryption_enabled',
  };

  static String _preferenceStorageKey(
    LocalDataIdentity identity,
    String portableKey,
  ) {
    if (!_accountPreferenceKeys.contains(portableKey)) return portableKey;
    return localDataPreferenceKey(identity, portableKey);
  }

  static bool _isSupportedPreferenceEntry(MapEntry<String, dynamic> entry) {
    return switch (entry.key) {
      _ when _stringPreferenceKeys.contains(entry.key) => entry.value is String,
      _ when _integerPreferenceKeys.contains(entry.key) => entry.value is int,
      _ when _booleanPreferenceKeys.contains(entry.key) => entry.value is bool,
      _ => _ignoredPreferenceKeys.contains(entry.key),
    };
  }

  static bool _isLegacyDeviceAppLockPreferenceEntry(
    MapEntry<String, dynamic> entry,
  ) {
    return switch (entry.key) {
      _ when _legacyDeviceAppLockStringPreferenceKeys.contains(entry.key) =>
        entry.value is String,
      _ when _legacyDeviceAppLockIntegerPreferenceKeys.contains(entry.key) =>
        entry.value is int,
      _ when _legacyDeviceAppLockBooleanPreferenceKeys.contains(entry.key) =>
        entry.value is bool,
      _ => false,
    };
  }

  BackupService(
    Ref ref, {
    BackupPreferenceStore? preferenceStore,
    SecureStorageService? secureStorage,
    @visibleForTesting
    void Function(BackupRestoreCrashPoint)? afterRestoreCrashPoint,
    @visibleForTesting
    Future<void> Function(Directory)? temporaryDirectoryDeleter,
  }) : _ref = ref,
       _preferenceStore = preferenceStore,
       _afterRestoreCrashPoint = afterRestoreCrashPoint,
       _temporaryDirectoryDeleter = temporaryDirectoryDeleter,
       _encryptionService = BackupEncryptionService(),
       _secureStorage = secureStorage ?? ref.read(secureStorageProvider),
       _fileService = BackupFileService(
         identity: (secureStorage ?? ref.read(secureStorageProvider))!
             .localDataIdentity,
       ),
       _localFileProvider = LocalFileProvider(
         identity: (secureStorage ?? ref.read(secureStorageProvider))!
             .localDataIdentity,
         platformInteractions: _AppLockPickerRunner(ref),
       );

  /// Writes [values] in order. With [rollForwardPreimage], the reporting answer
  /// is decided at its write, after earlier queued preference work has run.
  /// With [keepReportingRefusal], a no read at that moment is written again: the
  /// store's cache also shows a no that the device refused to save.
  Future<void> _restorePreferenceValues(
    BackupPreferenceStore store,
    Map<String, Object?> values, {
    Map<String, Object?>? rollForwardPreimage,
    bool keepReportingRefusal = false,
  }) => ThemePreferenceFormat.serialize(() async {
    // Only the desktop store publishes queued edits as one durable map.
    // Settle each group before deciding consent or advancing the journal.
    final batch =
        store is _SharedPreferencesBackupStore &&
        DesktopPreferences.isRegistered;
    final pending = <Future<bool>>[];
    Future<void> settle() async {
      final results = await Future.wait(pending);
      pending.clear();
      _requirePreferenceMutation(results.every((saved) => saved));
    }

    for (final entry in values.entries) {
      final reporting = entry.key == BackupReportingChoice.key;
      if (reporting && pending.isNotEmpty) await settle();
      final keepNo =
          reporting && keepReportingRefusal && store.get(entry.key) == false;
      final value = keepNo
          ? false
          : rollForwardPreimage != null && reporting
          ? _rollForwardReporting(store, entry.value, rollForwardPreimage)
          : entry.value;
      // Old journals can replay a bare yes on recovery. Never complete an
      // orphaned device record with an answer from a different installation.
      if (reporting &&
          value == true &&
          store.get(entry.key) != true &&
          store.get(BackupReportingChoice.explicitYesKey) != null) {
        continue;
      }
      final save = value == null
          ? store.remove(entry.key)
          : _setPreferenceValue(store, entry.key, value);
      if (batch && !reporting) {
        pending.add(save);
      } else {
        _requirePreferenceMutation(await save);
      }
    }
    if (pending.isNotEmpty) await settle();
  });

  _BackupOperationContext _beginOperation() {
    final identity = _ref.read(localDataIdentityProvider);
    final database = _ref.read(databaseProvider);
    final syncAuth = _ref.read(syncAuthProvider);
    final partitionController = _ref.read(
      localDataPartitionControllerProvider.notifier,
    );
    final clearSyncKey = _ref.read(syncEncryptionProvider.notifier).clearKey;
    final barrier = _ref.read(localDataExportOperationBarrierProvider);
    // Resolve providers before acquiring ownership: any read can throw.
    // Admission and registration below remain one synchronous operation.
    if (_ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready ||
        _ref.read(localDataIdentityProvider) != identity ||
        identity != _secureStorage.localDataIdentity ||
        database.localDataIdentity != identity) {
      throw const BackupException(
        'The active local data partition is unavailable for backup work',
        BackupErrorType.databaseError,
      );
    }
    return _BackupOperationContext(
      identity: identity,
      database: database,
      syncAuth: syncAuth,
      partitionController: partitionController,
      clearSyncKey: clearSyncKey,
      lease: barrier.begin(),
    );
  }

  void _requireCurrentOperation(_BackupOperationContext operation) {
    if (_ref.read(localDataIdentityProvider) != operation.identity ||
        _secureStorage.localDataIdentity != operation.identity) {
      throw const BackupException(
        'The active local data identity changed during the backup operation',
        BackupErrorType.databaseError,
      );
    }
  }

  Future<Directory> _createOperationTempDirectory(
    _BackupOperationContext operation,
    String purpose,
  ) async {
    _requireCurrentOperation(operation);
    final root = await getTemporaryDirectory();
    final canonicalRoot = await root.resolveSymbolicLinks();
    _requireCurrentOperation(operation);
    final partition = operation.identity.isGuest
        ? 'guest'
        : operation.identity.namespace!;
    final token =
        '$pid-${DateTime.now().microsecondsSinceEpoch}-'
        '${_nextOperationToken++}';
    final directory = Directory(
      p.join(canonicalRoot, 'unboundchat_backup', partition, '$purpose-$token'),
    );
    await directory.create(recursive: true);
    _requireCurrentOperation(operation);
    return directory;
  }

  Future<void> _deleteTemporaryDirectory(Directory directory) async {
    final deleter = _temporaryDirectoryDeleter;
    try {
      if (deleter != null) {
        await deleter(directory);
        return;
      }
      await directory.delete(recursive: true);
    } on FileSystemException catch (error) {
      throw BackupException(
        'Temporary backup data could not be removed securely',
        BackupErrorType.fileAccessDenied,
        error,
      );
    }
  }

  /// Get the Google Drive provider (lazy initialization)
  GoogleDriveProvider get googleDrive {
    _googleDriveProvider ??= GoogleDriveProvider(
      identity: _secureStorage.localDataIdentity,
      activeIdentity: () => _ref.read(localDataIdentityProvider),
    );
    return _googleDriveProvider!;
  }

  /// Get the S3-compatible storage provider (lazy initialization)
  S3BackupProvider get s3 {
    _s3BackupProvider ??= S3BackupProvider(secureStorage: _secureStorage);
    return _s3BackupProvider!;
  }

  /// Get the SMB network share provider (lazy initialization)
  NetworkShareBackupProvider get networkShare {
    _networkShareProvider ??= NetworkShareBackupProvider(
      secureStorage: _secureStorage,
    );
    return _networkShareProvider!;
  }

  /// Get the local file provider
  LocalFileProvider get localFile => _localFileProvider;

  static String unknownUploadReconciliationPreferenceKey(
    LocalDataIdentity identity,
    CloudProviderType provider,
  ) => localDataPreferenceKey(
    identity,
    '${unknownUploadReconciliationKeyPrefix}_${provider.name}',
  );

  Future<BackupUploadReconciliationRecord?> readUnknownUploadReconciliation(
    CloudProviderType provider,
  ) => _engine.readUnknownUploadReconciliation(provider);

  /// Create a backup, encrypted when a passphrase or key material is supplied.
  /// [customPath] selects the existing desktop backup-directory override.
  Future<BackupResult> createBackup({
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    BackupOptions options = BackupOptions.all,
    BackupProgressCallback? onProgress,
    String? customPath,
    BackupCancellationToken? cancellationToken,
  }) => _withManualRun(
    () => _engine.createBackup(
      securityKey: securityKey,
      keyMaterial: keyMaterial,
      options: options,
      onProgress: onProgress,
      customPath: customPath,
      cancellationToken: cancellationToken,
    ),
  );

  /// Upload a backup, optionally removing its local copy after confirmed success.
  /// A cleanup error never changes the confirmed upload outcome.
  Future<BackupResult> uploadBackup({
    required String filePath,
    required CloudProvider provider,
    BackupProgressCallback? onProgress,
    bool deleteLocalAfterUpload = true,
    BackupCancellationToken? cancellationToken,
  }) => _withManualRun(
    () => _engine.uploadBackup(
      filePath: filePath,
      provider: provider,
      onProgress: onProgress,
      deleteLocalAfterUpload: deleteLocalAfterUpload,
      cancellationToken: cancellationToken,
    ),
  );

  /// Classify an uncertain upload using the existing name-and-size evidence.
  /// This read does not upload, delete or run retention.
  Future<BackupReconcileOutcome> reconcileUnknownUpload({
    required CloudProvider provider,
    required String fileName,
    required int expectedSizeBytes,
  }) => _engine.reconcileUnknownUpload(
    provider: provider,
    fileName: fileName,
    expectedSizeBytes: expectedSizeBytes,
  );

  /// Create and upload once, retaining the local file when [keepLocal] is true.
  Future<BackupResult> createAndUploadBackup({
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    required CloudProvider provider,
    BackupOptions options = BackupOptions.all,
    BackupProgressCallback? onProgress,
    String? customPath,
    bool keepLocal = false,
    BackupCancellationToken? cancellationToken,
  }) => _withManualRun(
    () => _engine.createAndUploadBackup(
      securityKey: securityKey,
      keyMaterial: keyMaterial,
      provider: provider,
      options: options,
      onProgress: onProgress,
      customPath: customPath,
      keepLocal: keepLocal,
      cancellationToken: cancellationToken,
    ),
  );

  /// Create one archive and upload it to the selected providers in order.
  Future<BackupResult> createAndUploadBackupToProviders({
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    required List<CloudProvider> providers,
    BackupOptions options = BackupOptions.all,
    BackupProgressCallback? onProgress,
    String? customPath,
    bool keepLocal = false,
    BackupCancellationToken? cancellationToken,
  }) => _withManualRun(
    () => _engine.createAndUploadBackupToProviders(
      securityKey: securityKey,
      keyMaterial: keyMaterial,
      providers: providers,
      options: options,
      onProgress: onProgress,
      customPath: customPath,
      keepLocal: keepLocal,
      cancellationToken: cancellationToken,
    ),
  );

  late final BackupJobEngine _engine = BackupJobEngine(
    capture: BackupCaptureContext(
      identity: _secureStorage.localDataIdentity,
      beginOperation: () {
        final operation = _beginOperation();
        return BackupJobOperation(
          identity: operation.identity,
          database: operation.database,
          requireCurrent: () => _requireCurrentOperation(operation),
          releaseLease: operation.releaseLease,
          createTempDirectory: (purpose) =>
              _createOperationTempDirectory(operation, purpose),
        );
      },
      encryptionService: _encryptionService,
      fileService: _fileService,
      secureStorage: _secureStorage,
      preferenceStore: _restorePreferenceStore,
      preferenceKeys: _preferenceKeys,
      preferenceStorageKey: _preferenceStorageKey,
      readAnalyticsCallback: () {
        final analytics = _ref.read(engagementAnalyticsServiceProvider);
        return () => analytics.recordFeatureDetached('backup_create');
      },
      readPlatformBrightness: () =>
          WidgetsBinding.instance.platformDispatcher.platformBrightness,
      readMediaVault: () => _ref.read(hermesMediaVaultProvider),
      deleteTemporaryDirectory: _deleteTemporaryDirectory,
      createBackup: createBackup,
      uploadBackup: uploadBackup,
      readUnknownUploadReconciliation: readUnknownUploadReconciliation,
      reconcileUnknownUpload: reconcileUnknownUpload,
    ),
  );

  /// Restore from a backup file
  /// [securityKey] is only required if the backup is encrypted
  Future<RestoreResult> restoreFromFile({
    required String filePath,
    String? securityKey,
    BackupProgressCallback? onProgress,
    RestoreCancellationToken? cancellationToken,
    RestorePartialConfirmation? confirmPartialRestore,
  }) async {
    _BackupOperationContext? operation;
    try {
      operation = _beginOperation();
      final data = File(filePath);
      _requireCurrentOperation(operation);
      _throwIfRestoreCancelled(cancellationToken);
      return await _restoreFromData(
        operation: operation,
        data: data,
        confirmPartialRestore: confirmPartialRestore,
        securityKey: securityKey,
        onProgress: onProgress,
        cancellationToken: cancellationToken,
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        e is BackupException && e.type == BackupErrorType.cancelled
            ? LogEvents.backupRestoreCancelled
            : LogEvents.backupRestoreFailed,
        fields: {'phase': LogValue.token('file')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      if (BackupStorageCapacity.isOutOfSpace(e)) {
        return RestoreResult.failure(
          e is BackupException
              ? e.message
              : 'Not enough storage to restore backup',
          BackupErrorType.insufficientStorage,
        );
      }
      if (e is BackupException) {
        return RestoreResult.failure(e.message, e.type);
      }
      if (e is FileSystemException) {
        return RestoreResult.failure(
          e.toString(),
          BackupErrorType.fileAccessDenied,
        );
      }
      return RestoreResult.failure(e.toString(), BackupErrorType.unknown);
    } finally {
      try {
        await _localFileProvider.releaseImportedBackup(filePath);
      } finally {
        operation?.releaseLease();
      }
    }
  }

  /// Check if a backup file (by path) is encrypted
  Future<bool> isBackupFileEncrypted(String filePath) async {
    final file = await File(filePath).open();
    try {
      return isBackupEncrypted(await file.read(BackupFileHeader.headerSize));
    } finally {
      await file.close();
    }
  }

  /// Restore from a cloud backup
  /// [securityKey] is only required if the backup is encrypted
  Future<RestoreResult> restoreFromCloud({
    required String fileId,
    required CloudProvider provider,
    String? securityKey,
    BackupProgressCallback? onProgress,
    RestoreCancellationToken? cancellationToken,
    RestorePartialConfirmation? confirmPartialRestore,
  }) async {
    _BackupOperationContext? operation;
    Directory? downloadDirectory;
    try {
      operation = _beginOperation();
      _reportRestoreProgress(
        cancellationToken: cancellationToken,
        onProgress: onProgress,
        progress: const BackupProgress(
          stage: BackupStage.downloading,
          progress: 0.0,
        ),
      );

      downloadDirectory = await _createOperationTempDirectory(
        operation,
        'download',
      );
      final data = File(p.join(downloadDirectory.path, 'backup.unboundbackup'));
      try {
        var declaredBytes = 0;
        final stream = await provider.downloadBackupStream(
          fileId: fileId,
          onProgress: (downloaded, total) {
            if (total > declaredBytes) declaredBytes = total;
            _reportRestoreProgress(
              cancellationToken: cancellationToken,
              onProgress: onProgress,
              progress: BackupProgress(
                stage: BackupStage.downloading,
                progress: total > 0 ? downloaded / total : 0,
              ),
            );
          },
        );
        Stream<List<int>> admitted() async* {
          var admittedBytes = -1;
          await for (final chunk in stream) {
            if (declaredBytes > admittedBytes) {
              await BackupStorageCapacity.require(
                downloadDirectory!,
                3 * declaredBytes,
              );
              admittedBytes = declaredBytes;
            }
            yield chunk;
          }
        }

        await BackupBlob.writeStream(
          admitted(),
          data,
          check: () {
            _requireCurrentOperation(operation!);
            _throwIfRestoreCancelled(cancellationToken);
          },
        );
      } on BackupException {
        rethrow;
      } catch (error) {
        throw BackupException(
          'Cloud download outcome is unknown',
          BackupErrorType.cloudDownloadOutcomeUnknown,
          error,
        );
      }
      _requireCurrentOperation(operation);
      _throwIfRestoreCancelled(cancellationToken);

      return await _restoreFromData(
        operation: operation,
        data: data,
        confirmPartialRestore: confirmPartialRestore,
        securityKey: securityKey,
        cancellationToken: cancellationToken,
        onProgress: (progress) {
          // Scale progress for restore phase (download is 0-0.3, restore is 0.3-1.0)
          if (progress.stage != BackupStage.downloading) {
            onProgress?.call(
              BackupProgress(
                stage: progress.stage,
                progress: 0.3 + (progress.progress * 0.7),
                currentItem: progress.currentItem,
                processedItems: progress.processedItems,
                totalItems: progress.totalItems,
                cancellable: progress.cancellable,
              ),
            );
          }
        },
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        e is BackupException && e.type == BackupErrorType.cancelled
            ? LogEvents.backupRestoreCancelled
            : LogEvents.backupRestoreFailed,
        fields: {'phase': LogValue.token('cloud')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      if (BackupStorageCapacity.isOutOfSpace(e)) {
        return RestoreResult.failure(
          e is BackupException
              ? e.message
              : 'Not enough storage to restore backup',
          BackupErrorType.insufficientStorage,
        );
      }
      if (e is BackupException) {
        return RestoreResult.failure(e.message, e.type);
      }
      return RestoreResult.failure(e.toString(), BackupErrorType.unknown);
    } finally {
      try {
        if (downloadDirectory != null) {
          await BackupBlob.cleanupDirectory(
            downloadDirectory,
            reason: BackupCleanupReason.cloudDownload,
            delete: _deleteTemporaryDirectory,
          );
        }
      } finally {
        operation?.releaseLease();
      }
    }
  }

  /// Check if a backup file is encrypted
  bool isBackupEncrypted(Uint8List data) {
    return _encryptionService.isBackupEncrypted(data);
  }

  Future<void> protectCommittedMediaRestore() =>
      _protectCommittedMediaRestore();
  Future<void> recoverPendingRestore() => _recoverPendingRestore();

  Future<void> shareBackup({
    required String securityKey,
    BackupOptions options = BackupOptions.all,
    BackupProgressCallback? onProgress,
  }) async {
    final operation = _beginOperation();
    try {
      final result = await createBackup(
        securityKey: securityKey,
        options: options,
        onProgress: onProgress,
      );
      _requireCurrentOperation(operation);

      if (!result.success || result.filePath == null) {
        throw BackupException(
          result.error ?? 'Failed to create backup',
          result.errorType ?? BackupErrorType.unknown,
        );
      }

      await _localFileProvider.shareBackupFile(result.filePath!);
      _requireCurrentOperation(operation);
    } finally {
      operation.releaseLease();
    }
  }

  /// Import a backup file using file picker
  Future<ImportedBackupFile?> importBackupFile() async {
    return await _localFileProvider.importBackupFile();
  }

  /// Get backup statistics estimate before creating backup
  Future<BackupStatistics> estimateBackupSize() async {
    final attachments = await _getAttachmentsList();
    final projectVaultFiles = await _getProjectVaultFilesList();
    int attachmentsSize = 0;
    int attachmentsCount = 0;
    int projectFilesSize = 0;
    int projectFilesCount = 0;

    for (final path in attachments) {
      final file = File(path);
      if (await file.exists()) {
        final stat = await file.stat();
        attachmentsSize += stat.size;
        attachmentsCount++;
      }
    }
    for (final path in projectVaultFiles) {
      final file = File(path);
      if (await file.exists()) {
        final stat = await file.stat();
        projectFilesSize += stat.size;
        projectFilesCount++;
      }
    }

    // Get database file size
    int databaseSize = 0;
    try {
      final dbFile = await _ref.read(databaseProvider).resolveDatabaseFile();
      if (await dbFile.exists()) {
        final stat = await dbFile.stat();
        databaseSize = stat.size;
      }
    } catch (e) {
      // DB size is informational only — backup proceeds regardless.
      AppLogger.instance.event(LogEvents.backupEstimateDatabaseTrace, error: e);
    }

    // Estimate settings size (SharedPreferences + API keys)
    // This is typically small (~10-50KB) but we'll estimate based on content
    const settingsSize = 50 * 1024; // 50KB estimate for settings/prefs/API keys

    // Get counts from database
    final db = _ref.read(databaseProvider);
    Future<int> count(String table) async =>
        (await db
                .customSelect('SELECT COUNT(*) AS row_count FROM $table')
                .getSingle())
            .read<int>('row_count');
    final folders = await count('folders');
    final prompts = await count('system_prompts');
    final conversations = await count('conversations');
    final messages = await count('messages');

    return BackupStatistics(
      foldersCount: folders,
      systemPromptsCount: prompts,
      conversationsCount: conversations,
      messagesCount: messages,
      attachmentsCount: attachmentsCount,
      attachmentsSizeBytes: attachmentsSize,
      projectFilesCount: projectFilesCount,
      projectFilesSizeBytes: projectFilesSize,
      databaseSizeBytes: databaseSize,
      settingsSizeBytes: settingsSize,
    );
  }

  // Private helper methods

  Future<List<String>> _getAttachmentsList() async {
    final db = _ref.read(databaseProvider);
    final attachments = await db.select(db.attachments).get();
    return attachments.map((a) => a.filePath).toList();
  }

  Future<List<String>> _getProjectVaultFilesList() async {
    final db = _ref.read(databaseProvider);
    final paths = <String>{};
    final files = await db.select(db.projectFiles).get();
    for (final file in files) {
      paths.add(file.filePath);
    }
    final revisions = await db.select(db.projectFileRevisions).get();
    for (final revision in revisions) {
      paths.add(revision.filePath);
    }
    return paths.toList(growable: false);
  }
}

final class _RestoreRecoveryRun {
  final completion = Completer<void>();
}

final class _RestoreStageOwner {
  bool controlledRecovery = false;
  Future<void> Function()? reconcileTaskReminders;
}

final class _BackupOperationContext {
  _BackupOperationContext({
    required this.identity,
    required this.database,
    required this.syncAuth,
    required this.partitionController,
    required this.clearSyncKey,
    required LocalDataExportOperationLease lease,
  }) : _lease = lease;

  final LocalDataIdentity identity;
  final AppDatabase database;
  final SyncAuthService syncAuth;
  final LocalDataPartitionController partitionController;
  final void Function() clearSyncKey;
  LocalDataExportOperationLease? _lease;
  _RestoreStageOwner? restoreStageOwner;

  void releaseRestoreStageOwnership() {
    if (identical(
      BackupService._liveRestoreStageOwners[identity],
      restoreStageOwner,
    )) {
      BackupService._liveRestoreStageOwners.remove(identity);
      RestoreGuard.restoring.remove(identity);
    }
  }

  void resumeLease(LocalDataExportOperationBarrier barrier) {
    _lease = barrier.begin();
  }

  void releaseLease() {
    _lease?.release();
    _lease = null;
  }
}

final class _PostInstallBackupException extends BackupException {
  _PostInstallBackupException(String message, Object? originalError)
    : super(message, BackupErrorType.databaseError, originalError);

  @override
  String get errorCode => AppErrorCode.backupPostInstallFailure;
}

final class _RestorePlaintextCleanupException extends BackupException {
  _RestorePlaintextCleanupException(Object cause)
    : super(
        'Temporary restore database could not be removed securely',
        BackupErrorType.fileAccessDenied,
        cause,
      );
}

final class _RestoreFinalizationBackupException extends BackupException {
  _RestoreFinalizationBackupException(String message, Object? originalError)
    : super(message, BackupErrorType.databaseError, originalError);

  @override
  String get errorCode => AppErrorCode.backupRestoreFinalizationFailure;
}

/// Provider for the backup service
final backupServiceProvider = Provider<BackupService>((ref) {
  return BackupService(ref, secureStorage: ref.watch(secureStorageProvider));
});

/// Binds virtual facade methods without exposing provider lookup to the engine.
final class BackupFacadeJobOperations implements BackupJobOperations {
  const BackupFacadeJobOperations(this._service);
  final BackupService _service;
  @override
  CloudProvider get googleDrive => _service.googleDrive;
  @override
  CloudProvider get s3 => _service.s3;
  @override
  CloudProvider get networkShare => _service.networkShare;
  @override
  Future<void> cleanupLocal(int keepCount) =>
      _service.localFile.cleanupOldBackups(keepCount);
  @override
  Future<void> cleanupGoogleDrive(int keepCount) =>
      _service.googleDrive.cleanupOldBackups(keepCount);
  @override
  Future<BackupResult> createBackup({
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    BackupOptions options = BackupOptions.all,
    BackupProgressCallback? onProgress,
    String? customPath,
    BackupCancellationToken? cancellationToken,
  }) => _service.createBackup(
    securityKey: securityKey,
    keyMaterial: keyMaterial,
    options: options,
    onProgress: onProgress,
    customPath: customPath,
    cancellationToken: cancellationToken,
  );

  @override
  Future<BackupResult> createAndUploadBackupToProviders({
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    required List<CloudProvider> providers,
    BackupOptions options = BackupOptions.all,
    BackupProgressCallback? onProgress,
    String? customPath,
    bool keepLocal = false,
    BackupCancellationToken? cancellationToken,
  }) => _service.createAndUploadBackupToProviders(
    securityKey: securityKey,
    keyMaterial: keyMaterial,
    providers: providers,
    options: options,
    onProgress: onProgress,
    customPath: customPath,
    keepLocal: keepLocal,
    cancellationToken: cancellationToken,
  );
}

/// Resolves app lock only when a picker actually opens, so constructing the
/// backup service never builds (and loads settings for) the lock service.
final class _AppLockPickerRunner implements TrustedPlatformInteractionRunner {
  const _AppLockPickerRunner(this._ref);

  final Ref _ref;

  @override
  Future<T> runTrustedPlatformInteraction<T>(Future<T> Function() action) =>
      _ref
          .read(appLockServiceProvider.notifier)
          .runTrustedPlatformInteraction(action);
}
