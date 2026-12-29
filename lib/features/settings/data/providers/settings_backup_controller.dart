// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/platform_ui.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../services/backup/backup_job_context.dart';
import '../../../../services/backup/backup_job_engine.dart';
import '../../../../services/backup/backup_file_service.dart';
import '../../../../services/backup/backup_models.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/backup/backup_scheduler.dart';
import '../../../../services/backup/backup_service.dart';
import '../../../../services/backup/cloud_providers/cloud_provider.dart';
import '../../../../services/subscription/premium_features.dart';
import '../../../../services/subscription/subscription_providers.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../../../shared/providers/connectivity_provider.dart';

export '../../../../services/backup/backup_job_context.dart'
    show BackupCallerLifetime, BackupJobPresentationHooks, BackupJobEncryption;
export '../../../../services/backup/backup_job_engine.dart'
    show BackupJobEngine, BackupForegroundMode;

final settingsBackupControllerProvider = Provider<SettingsBackupController>(
  SettingsBackupController.new,
);

final backupPartitionLifecycleProvider = Provider<BackupPartitionLifecycle>(
  (_) => BackupPartitionLifecycle(),
);

final settingsBackupSchedulerProvider = Provider<BackupScheduler>((ref) {
  final scheduler = BackupScheduler.create(
    identity: ref.watch(localDataIdentityProvider),
  );
  ref.onDispose(scheduler.stopScheduler);
  return scheduler;
});

class SettingsBackupController {
  SettingsBackupController(this._ref);

  final Ref _ref;

  BackupService get _backupService => _ref.read(backupServiceProvider);

  Future<void> runForegroundBackup({
    required BackupJobEngine engine,
    required BackupCallerLifetime lifetime,
    required BackupJobPresentationHooks hooks,
    required BackupForegroundMode mode,
  }) {
    final identity = _ref.read(localDataIdentityProvider);
    return engine.runForeground(
      BackupJobContext(
        identity: identity,
        lifetime: lifetime,
        isReadyPartition: () {
          final partition = _ref.read(localDataPartitionControllerProvider);
          return _ref.read(localDataPartitionAccessProvider) ==
                  LocalDataPartitionAccess.ready &&
              partition.isReady &&
              partition.activeIdentity == identity &&
              _ref.read(localDataIdentityProvider) == identity;
        },
        readIdentity: () => _ref.read(localDataIdentityProvider),
        readLifecycle: () => _ref.read(backupPartitionLifecycleProvider),
        hasEntitlement: () =>
            _ref.read(featureUnlockedProvider(PremiumFeature.localBackup)),
        readTransports: readConnectivityTransports,
        readOperations: () => BackupFacadeJobOperations(_backupService),
        readScheduler: () {
          final scheduler = _ref.read(settingsBackupSchedulerProvider);
          return BackupJobSchedule(
            readPendingBackup: scheduler.readPendingBackup,
            shouldRunBackup: scheduler.shouldRunBackup,
            completePendingBackup: scheduler.completePendingBackup,
            execute:
                ({
                  required keyMaterial,
                  required completionIsCurrent,
                  required onConfirmedFailure,
                }) => scheduler.checkAndExecutePendingBackup(
                  keyMaterial: keyMaterial,
                  backupService: _backupService,
                  completionIsCurrent: completionIsCurrent,
                  onConfirmedFailure: onConfirmedFailure,
                ),
          );
        },
        hooks: hooks,
      ),
      mode: mode,
    );
  }

  Future<bool> isGoogleDriveConnected() async {
    if (PlatformUI.isDesktop) return false;
    return _backupService.googleDrive.isAuthenticated();
  }

  Future<SettingsGoogleDriveSnapshot> getGoogleDriveSnapshot() async {
    final backupService = _backupService;
    if (PlatformUI.isDesktop) {
      return const SettingsGoogleDriveSnapshot(isConnected: false);
    }

    final cachedUserInfo = await backupService.googleDrive.getCachedUserInfo();
    final isLive = await backupService.googleDrive.isAuthenticated();
    if (!isLive) {
      return SettingsGoogleDriveSnapshot(
        isConnected: cachedUserInfo != null,
        isLive: false,
        userInfo: cachedUserInfo,
      );
    }

    return SettingsGoogleDriveSnapshot(
      isConnected: true,
      isLive: true,
      userInfo: await backupService.googleDrive.getUserInfo(),
      quota: await backupService.googleDrive.getStorageQuota(),
    );
  }

  Future<AuthResult> signInToGoogleDrive() {
    return _backupService.googleDrive.signIn();
  }

  Future<void> signOutFromGoogleDrive() {
    return _backupService.googleDrive.signOut();
  }

  Future<AuthResult> ensureGoogleDriveReady({
    required bool allowUserInteraction,
  }) {
    return _backupService.googleDrive.ensureAuthenticated(
      allowUserInteraction: allowUserInteraction,
    );
  }

  Future<bool> isS3Connected() {
    return _backupService.s3.isAuthenticated();
  }

  Future<bool> isNetworkShareConnected() {
    return _backupService.networkShare.isAuthenticated();
  }

  Future<SettingsRemoteBackupSnapshot<S3BackupConfig>> getS3Snapshot() async {
    final backupService = _backupService;
    final config = await backupService.s3.getConfig();
    if (config == null) {
      return const SettingsRemoteBackupSnapshot(isConnected: false);
    }
    return SettingsRemoteBackupSnapshot(
      isConnected: await backupService.s3.isAuthenticated(),
      config: config,
      userInfo: await backupService.s3.getUserInfo(),
      quota: await backupService.s3.getStorageQuota(),
    );
  }

  Future<SettingsRemoteBackupSnapshot<NetworkShareBackupConfig>>
  getNetworkShareSnapshot() async {
    final backupService = _backupService;
    final config = await backupService.networkShare.getConfig();
    if (config == null) {
      return const SettingsRemoteBackupSnapshot(isConnected: false);
    }
    return SettingsRemoteBackupSnapshot(
      isConnected: await backupService.networkShare.isAuthenticated(),
      config: config,
      userInfo: await backupService.networkShare.getUserInfo(),
      quota: await backupService.networkShare.getStorageQuota(),
    );
  }

  Future<AuthResult> saveS3Config({
    required S3BackupConfig config,
    required S3BackupCredentials credentials,
    bool preserveExistingCredentials = false,
  }) async {
    final backupService = _backupService;
    await backupService.s3.saveConfig(
      config: config,
      credentials: credentials,
      preserveExistingCredentials: preserveExistingCredentials,
    );
    return backupService.s3.signIn();
  }

  Future<AuthResult> testS3Config({
    required S3BackupConfig config,
    required S3BackupCredentials credentials,
    bool preserveExistingCredentials = false,
  }) async {
    try {
      await _backupService.s3.testConnection(
        config: config,
        credentials: credentials,
        preserveExistingCredentials: preserveExistingCredentials,
      );
      return AuthResult.success();
    } catch (e) {
      return AuthResult.error(_sanitizeConnectionError(e));
    }
  }

  Future<AuthResult> saveNetworkShareConfig({
    required NetworkShareBackupConfig config,
    required NetworkShareCredentials credentials,
    bool preserveExistingCredentials = false,
  }) async {
    final backupService = _backupService;
    await backupService.networkShare.saveConfig(
      config: config,
      credentials: credentials,
      preserveExistingCredentials: preserveExistingCredentials,
    );
    return backupService.networkShare.signIn();
  }

  Future<AuthResult> testNetworkShareConfig({
    required NetworkShareBackupConfig config,
    required NetworkShareCredentials credentials,
    bool preserveExistingCredentials = false,
  }) async {
    try {
      await _backupService.networkShare.testConnection(
        config: config,
        credentials: credentials,
        preserveExistingCredentials: preserveExistingCredentials,
      );
      return AuthResult.success();
    } catch (e) {
      return AuthResult.error(_sanitizeConnectionError(e));
    }
  }

  Future<void> disconnectS3() {
    return _backupService.s3.signOut();
  }

  Future<void> disconnectNetworkShare() {
    return _backupService.networkShare.signOut();
  }

  Future<int> countRemoteBackups(CloudProviderType providerType) async {
    final CloudProvider? provider = switch (providerType) {
      CloudProviderType.s3 => _backupService.s3,
      CloudProviderType.networkShare => _backupService.networkShare,
      CloudProviderType.googleDrive => _backupService.googleDrive,
      _ => null,
    };
    if (provider == null || !await provider.isAuthenticated()) return 0;
    return (await provider.listBackups()).length;
  }

  Future<void> deleteRemoteDestination({
    required CloudProviderType providerType,
    required bool purgeBackups,
  }) async {
    final CloudProvider? provider = switch (providerType) {
      CloudProviderType.s3 => _backupService.s3,
      CloudProviderType.networkShare => _backupService.networkShare,
      _ => null,
    };
    if (provider == null) return;
    if (purgeBackups && await provider.isAuthenticated()) {
      await _deleteAllProviderBackups(provider);
    }
    await provider.signOut();
  }

  Future<List<CloudBackupInfo>> listCloudBackups(
    CloudProviderType providerType,
  ) async {
    final backupService = _backupService;
    switch (providerType) {
      case CloudProviderType.googleDrive:
        if (PlatformUI.isDesktop) return [];
        if (!await backupService.googleDrive.isAuthenticated()) return [];
        return backupService.googleDrive.listBackups();
      case CloudProviderType.s3:
        if (!await backupService.s3.isAuthenticated()) return [];
        return backupService.s3.listBackups();
      case CloudProviderType.networkShare:
        if (!await backupService.networkShare.isAuthenticated()) return [];
        return backupService.networkShare.listBackups();
      default:
        return [];
    }
  }

  Future<List<LocalBackupInfo>> listLocalBackups({
    BackupCancellationToken? cancellationToken,
  }) async {
    final backups = await _backupService.localFile.listBackups(
      cancellationToken: cancellationToken,
    );
    return backups
        .map(
          (b) => LocalBackupInfo(
            filePath: b.id,
            fileName: b.fileName,
            createdAt: b.createdAt,
            fileSize: b.fileSize,
          ),
        )
        .toList();
  }

  Future<BackupStatistics> estimateBackupSize() {
    return _backupService.estimateBackupSize();
  }

  Future<void> saveScheduledBackupSettings(
    ScheduledBackupSettings settings,
  ) async {
    if (settings.enabled &&
        !_ref.read(featureUnlockedProvider(PremiumFeature.localBackup))) {
      settings = settings.copyWith(enabled: false);
    }
    await _ref.read(settingsBackupSchedulerProvider).saveSettings(settings);
  }

  Future<BackupResult> createBackup({
    required bool backupToLocal,
    required bool backupToCloud,
    bool backupToS3 = false,
    bool backupToNetworkShare = false,
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    BackupProgressCallback? onProgress,
    String? customPath,
    BackupCancellationToken? cancellationToken,
  }) async {
    if (backupToLocal &&
        !_ref.read(featureUnlockedProvider(PremiumFeature.localBackup))) {
      return BackupResult.failure(
        'Local backup requires Pro',
        BackupErrorType.unknown,
      );
    }
    if (backupToCloud &&
        !_ref.read(featureUnlockedProvider(PremiumFeature.googleDriveBackup))) {
      return BackupResult.failure(
        'Google Drive backup requires Pro',
        BackupErrorType.unknown,
      );
    }
    if ((backupToS3 || backupToNetworkShare) &&
        !_ref.read(featureUnlockedProvider(PremiumFeature.googleDriveBackup))) {
      return BackupResult.failure(
        'Remote backup requires Pro',
        BackupErrorType.unknown,
      );
    }

    if ((backupToCloud || backupToS3 || backupToNetworkShare) &&
        keyMaterial == null &&
        (securityKey == null || securityKey.isEmpty)) {
      return BackupResult.failure(
        'Remote backup requires encryption',
        BackupErrorType.encryptionFailed,
      );
    }

    final backupService = _backupService;
    final remoteProviders = <CloudProvider>[
      if (backupToCloud) backupService.googleDrive,
      if (backupToS3) backupService.s3,
      if (backupToNetworkShare) backupService.networkShare,
    ];

    if (remoteProviders.isNotEmpty) {
      final result = await backupService.createAndUploadBackupToProviders(
        securityKey: securityKey,
        keyMaterial: keyMaterial,
        providers: remoteProviders,
        onProgress: onProgress,
        customPath: customPath,
        keepLocal: backupToLocal,
        cancellationToken: cancellationToken,
      );

      return result;
    }

    return backupService.createBackup(
      securityKey: securityKey,
      keyMaterial: keyMaterial,
      onProgress: onProgress,
      customPath: customPath,
      cancellationToken: cancellationToken,
    );
  }

  Future<int?> fileSize(String filePath) async {
    try {
      final file = File(filePath);
      if (await file.exists()) {
        return file.length();
      }
      // ignore: empty_catches
    } catch (_) {
      // File size is informational; missing is acceptable.
    }
    return null;
  }

  Future<void> cleanupOldBackups({
    required bool local,
    required bool cloud,
    required int keepCount,
  }) async {
    final backupService = _backupService;
    if (local) {
      await backupService.localFile.cleanupOldBackups(keepCount);
    }
    if (cloud) {
      await backupService.googleDrive.cleanupOldBackups(keepCount);
    }
  }

  Future<void> cleanupOldRemoteBackups({
    required CloudProviderType providerType,
    required int keepCount,
  }) async {
    final identity = _ref.read(localDataIdentityProvider);
    final backupService = _backupService;
    switch (providerType) {
      case CloudProviderType.googleDrive:
        await backupService.googleDrive.cleanupOldBackups(keepCount);
        break;
      case CloudProviderType.s3:
        await _cleanupProviderBackups(backupService.s3, keepCount, identity);
        break;
      case CloudProviderType.networkShare:
        await _cleanupProviderBackups(
          backupService.networkShare,
          keepCount,
          identity,
        );
        break;
      default:
        break;
    }
  }

  Future<void> shareLatestLocalBackup() async {
    final backupService = _backupService;
    final backups = await backupService.localFile.listBackups();
    if (backups.isEmpty) {
      throw const BackupException(
        'No backups yet',
        BackupErrorType.fileAccessDenied,
      );
    }
    await backupService.localFile.shareBackupFile(backups.first.id);
  }

  Future<String?> saveLatestLocalBackupCopy() async {
    final backupService = _backupService;
    final backups = await backupService.localFile.listBackups();
    if (backups.isEmpty) {
      throw const BackupException(
        'No backups yet',
        BackupErrorType.fileAccessDenied,
      );
    }

    final lastBackup = backups.first;
    return backupService.localFile.saveBackupFileToSelectedLocation(
      source: File(lastBackup.id),
      suggestedFileName: lastBackup.fileName,
    );
  }

  Future<SettingsImportedBackupFile?> pickBackupFile() async {
    // Capture the provider before the picker can outlive this account's Ref.
    final service = _backupService;
    final local = service.localFile;
    final file = await service.importBackupFile();
    if (file == null) return null;
    final path = file.filePath;
    if (path == null) return const SettingsImportedBackupFile();
    local.claimImportedBackup(path);
    return SettingsImportedBackupFile.owned(
      filePath: path,
      cleanup: () => local.releaseImportedBackup(path, releaseClaim: true),
    );
  }

  Future<void> deleteLocalBackup(String filePath) {
    return _backupService.localFile.deleteBackup(filePath);
  }

  Future<void> deleteCloudBackup(String fileId) {
    return _backupService.googleDrive.deleteBackup(fileId);
  }

  Future<void> deleteRemoteBackup({
    required CloudProviderType providerType,
    required String fileId,
  }) {
    switch (providerType) {
      case CloudProviderType.googleDrive:
        return _backupService.googleDrive.deleteBackup(fileId);
      case CloudProviderType.s3:
        return _backupService.s3.deleteBackup(fileId);
      case CloudProviderType.networkShare:
        return _backupService.networkShare.deleteBackup(fileId);
      default:
        return Future.value();
    }
  }

  Future<bool> isBackupFileEncrypted(String filePath) {
    return _backupService.isBackupFileEncrypted(filePath);
  }

  Future<RestoreResult> restoreFromCloud({
    required String fileId,
    CloudProviderType providerType = CloudProviderType.googleDrive,
    String? securityKey,
    BackupProgressCallback? onProgress,
    RestoreCancellationToken? cancellationToken,
    RestorePartialConfirmation? confirmPartialRestore,
  }) {
    final backupService = _backupService;
    final provider = switch (providerType) {
      CloudProviderType.s3 => backupService.s3,
      CloudProviderType.networkShare => backupService.networkShare,
      _ => backupService.googleDrive,
    };
    return backupService.restoreFromCloud(
      fileId: fileId,
      provider: provider,
      securityKey: securityKey,
      onProgress: onProgress,
      cancellationToken: cancellationToken,
      confirmPartialRestore: confirmPartialRestore,
    );
  }

  Future<RestoreResult> restoreFromFile({
    required String filePath,
    String? securityKey,
    BackupProgressCallback? onProgress,
    RestoreCancellationToken? cancellationToken,
    RestorePartialConfirmation? confirmPartialRestore,
  }) {
    return _backupService.restoreFromFile(
      filePath: filePath,
      securityKey: securityKey,
      onProgress: onProgress,
      cancellationToken: cancellationToken,
      confirmPartialRestore: confirmPartialRestore,
    );
  }

  Future<void> _cleanupProviderBackups(
    CloudProvider provider,
    int keepCount,
    LocalDataIdentity identity,
  ) async {
    final backups = await BackupFileService.ownedCloudBackups(
      await provider.listBackups(),
      identity: identity,
    );
    if (backups.length <= keepCount) return;
    for (var i = keepCount; i < backups.length; i++) {
      await provider.deleteBackup(backups[i].id);
    }
  }

  Future<void> _deleteAllProviderBackups(CloudProvider provider) async {
    final backups = await provider.listBackups();
    for (final backup in backups) {
      await provider.deleteBackup(backup.id);
    }
  }

  String _sanitizeConnectionError(Object error) {
    if (error is BackupException) return error.message;
    return 'Connection test failed (${error.runtimeType})';
  }
}

class SettingsGoogleDriveSnapshot {
  const SettingsGoogleDriveSnapshot({
    required this.isConnected,
    this.isLive = false,
    this.userInfo,
    this.quota,
  });

  final bool isConnected;
  final bool isLive;
  final CloudUserInfo? userInfo;
  final StorageQuota? quota;
}

class SettingsImportedBackupFile {
  const SettingsImportedBackupFile({this.filePath}) : _owner = null;

  SettingsImportedBackupFile.owned({
    required this.filePath,
    required Future<void> Function() cleanup,
  }) : _owner = _ImportedBackupOwner(cleanup);

  final String? filePath;
  final _ImportedBackupOwner? _owner;

  Future<void> release() => _owner?.release() ?? Future<void>.value();

  /// Keeps staged bytes until the supplied read or restore actually settles.
  Future<T> withLease<T>(Future<T> Function() action) async {
    final owner = _owner;
    if (owner != null) {
      if (owner.released) throw StateError('Import selection already released');
      owner.leases++;
    }
    try {
      return await action();
    } finally {
      if (owner != null) {
        owner.leases--;
        await owner.cleanupIfUnused();
      }
    }
  }
}

class _ImportedBackupOwner {
  _ImportedBackupOwner(this.cleanup) {
    AppLogger.instance.event(
      LogEvents.performanceLifecycleCallbackObserved,
      fields: {
        'entityKind': LogValue.token('backup_import'),
        'generation': LogValue.count(generation),
        'state': LogValue.token('selected'),
      },
    );
  }

  static int _nextGeneration = 0;
  final int generation = ++_nextGeneration;

  final Future<void> Function() cleanup;
  bool released = false;
  int leases = 0;
  Future<void>? _cleanup;

  Future<void> release() {
    released = true;
    AppLogger.instance.event(
      LogEvents.performanceLifecycleCallbackObserved,
      fields: {
        'entityKind': LogValue.token('backup_import'),
        'generation': LogValue.count(generation),
        'state': LogValue.token('release_requested'),
        'count': LogValue.count(leases),
      },
    );
    return cleanupIfUnused();
  }

  Future<void> cleanupIfUnused() {
    if (!released || leases != 0) return Future<void>.value();
    return _cleanup ??= _runCleanup();
  }

  Future<void> _runCleanup() async {
    final stopwatch = Stopwatch()..start();
    try {
      await cleanup();
      AppLogger.instance.event(
        LogEvents.performanceLifecycleCallbackObserved,
        fields: {
          'entityKind': LogValue.token('backup_import'),
          'generation': LogValue.count(generation),
          'state': LogValue.token('released'),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupRestoreCleanupDegraded,
        fields: {
          'entityKind': LogValue.token('backup_import'),
          'generation': LogValue.count(generation),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.backupFileAccessDenied,
          ),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }
}

class SettingsRemoteBackupSnapshot<T> {
  const SettingsRemoteBackupSnapshot({
    required this.isConnected,
    this.config,
    this.userInfo,
    this.quota,
  });

  final bool isConnected;
  final T? config;
  final CloudUserInfo? userInfo;
  final StorageQuota? quota;
}
