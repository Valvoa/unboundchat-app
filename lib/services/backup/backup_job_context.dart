// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' show Brightness, PlatformDispatcher;

import 'package:connectivity_plus/connectivity_plus.dart';

import '../../core/database/database.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../features/hermes/hermes_media.dart';
import '../storage/secure_storage_service.dart';
import 'backup_encryption_service.dart';
import 'backup_file_service.dart';
import 'backup_models.dart';
import 'backup_scheduler.dart' show BackupPartitionLifecycle;
import 'cloud_providers/cloud_provider.dart';

abstract interface class BackupPreferenceStore {
  Object? get(String key);
  Future<bool> remove(String key);
  Future<bool> setBool(String key, bool value);
  Future<bool> setInt(String key, int value);
  Future<bool> setDouble(String key, double value);
  Future<bool> setString(String key, String value);
  Future<bool> setStringList(String key, List<String> value);
}

typedef BackupCreateOperation =
    Future<BackupResult> Function({
      String? securityKey,
      BackupEncryptionKeyMaterial? keyMaterial,
      BackupOptions options,
      BackupProgressCallback? onProgress,
      String? customPath,
      BackupCancellationToken? cancellationToken,
    });

typedef BackupUploadOperation =
    Future<BackupResult> Function({
      required String filePath,
      required CloudProvider provider,
      BackupProgressCallback? onProgress,
      bool deleteLocalAfterUpload,
      BackupCancellationToken? cancellationToken,
    });

typedef BackupCreateManyOperation =
    Future<BackupResult> Function({
      String? securityKey,
      BackupEncryptionKeyMaterial? keyMaterial,
      required List<CloudProvider> providers,
      BackupOptions options,
      BackupProgressCallback? onProgress,
      String? customPath,
      bool keepLocal,
      BackupCancellationToken? cancellationToken,
    });

typedef BackupReconcileOperation =
    Future<BackupReconcileOutcome> Function({
      required CloudProvider provider,
      required String fileName,
      required int expectedSizeBytes,
    });

/// Narrow backup operations supplied by a captured account adapter.
abstract class BackupJobOperations {
  CloudProvider get googleDrive;
  CloudProvider get s3;
  CloudProvider get networkShare;
  Future<void> cleanupLocal(int keepCount);
  Future<void> cleanupGoogleDrive(int keepCount);
  Future<BackupResult> createBackup({
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    BackupOptions options = BackupOptions.all,
    BackupProgressCallback? onProgress,
    String? customPath,
    BackupCancellationToken? cancellationToken,
  });
  Future<BackupResult> createAndUploadBackupToProviders({
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    required List<CloudProvider> providers,
    BackupOptions options = BackupOptions.all,
    BackupProgressCallback? onProgress,
    String? customPath,
    bool keepLocal = false,
    BackupCancellationToken? cancellationToken,
  });
}

/// Caller validity is independent of any presentation object's lifetime.
final class BackupCallerLifetime {
  bool _alive = true;
  bool get isAlive => _alive;
  void invalidate() => _alive = false;
}

/// Values read after encryption settings finish loading.
typedef BackupJobEncryptionState = ({
  bool isEncryptionEnabled,
  bool hasEncryptionKey,
  bool isLoading,
});

/// Keeps settings resolution and key lookup at their original lazy boundaries.
final class BackupJobEncryption {
  const BackupJobEncryption({
    required this.waitForResolution,
    required this.readState,
    required this.getEncryptionKey,
  });
  final Future<void> Function() waitForResolution;
  final BackupJobEncryptionState Function() readState;
  final Future<BackupEncryptionKeyMaterial?> Function() getEncryptionKey;
}

/// Existing status and settings operations, bound in the presentation adapter.
final class BackupJobPresentationHooks {
  const BackupJobPresentationHooks({
    required this.disableSchedule,
    required this.readSettings,
    required this.readEncryption,
    required this.publishSuccess,
    required this.publishFailure,
    required this.invalidateComprehensive,
    required this.invalidateLocal,
    required this.invalidateCloud,
  });
  final Future<void> Function() disableSchedule;
  final ScheduledBackupSettings Function() readSettings;
  final BackupJobEncryption Function() readEncryption;
  final Future<void> Function(LocalDataIdentity, LastBackupInfo) publishSuccess;
  final Future<bool> Function(LocalDataIdentity, BackupResult) publishFailure;
  final void Function() invalidateComprehensive;
  final void Function() invalidateLocal;
  final void Function(CloudProviderType) invalidateCloud;
}

/// Foreground schedule reads retain the platform adapter's marker semantics.
final class BackupJobSchedule {
  const BackupJobSchedule({
    required this.readPendingBackup,
    required this.shouldRunBackup,
    required this.completePendingBackup,
    this.execute,
  });
  final Future<String?> Function() readPendingBackup;
  final Future<bool> Function() shouldRunBackup;
  final Future<bool> Function(String) completePendingBackup;
  final Future<bool> Function({
    required BackupEncryptionKeyMaterial keyMaterial,
    required bool Function() completionIsCurrent,
    required Future<void> Function(BackupResult) onConfirmedFailure,
  })?
  execute;
}

/// Account-bound inputs for one foreground scheduled request.
final class BackupJobContext {
  const BackupJobContext({
    required this.identity,
    required this.lifetime,
    required this.isReadyPartition,
    required this.readIdentity,
    required this.readLifecycle,
    required this.hasEntitlement,
    required this.readTransports,
    required this.readOperations,
    required this.readScheduler,
    required this.hooks,
  });
  final LocalDataIdentity identity;
  final BackupCallerLifetime lifetime;
  final bool Function() isReadyPartition;
  final LocalDataIdentity Function() readIdentity;
  final BackupPartitionLifecycle Function() readLifecycle;
  final bool Function() hasEntitlement;
  final Future<List<ConnectivityResult>> Function() readTransports;
  final BackupJobOperations Function() readOperations;
  final BackupJobSchedule Function() readScheduler;
  final BackupJobPresentationHooks hooks;
}

/// One admitted export owns its database until every nested lease is released.
final class BackupJobOperation {
  const BackupJobOperation({
    required this.identity,
    required this.database,
    required this.requireCurrent,
    required this.releaseLease,
    required this.createTempDirectory,
  });
  final LocalDataIdentity identity;
  final AppDatabase database;
  final void Function() requireCurrent;
  final void Function() releaseLease;
  final Future<Directory> Function(String purpose) createTempDirectory;
}

/// Capture dependencies are resolved by the facade, with timing-sensitive reads
/// deferred until the same stage that used to read them.
final class BackupCaptureContext {
  const BackupCaptureContext({
    required this.identity,
    required this.beginOperation,
    required this.encryptionService,
    required this.fileService,
    required this.secureStorage,
    required this.preferenceStore,
    required this.preferenceKeys,
    required this.preferenceStorageKey,
    required this.readAnalyticsCallback,
    this.readPlatformBrightness,
    required this.readMediaVault,
    required this.deleteTemporaryDirectory,
    required this.createBackup,
    required this.uploadBackup,
    required this.readUnknownUploadReconciliation,
    required this.reconcileUnknownUpload,
  });
  final LocalDataIdentity identity;
  final BackupJobOperation Function() beginOperation;
  final BackupEncryptionService encryptionService;
  final BackupFileService fileService;
  final SecureStorageService secureStorage;
  final Future<BackupPreferenceStore> Function() preferenceStore;
  final Set<String> preferenceKeys;
  final String Function(LocalDataIdentity, String) preferenceStorageKey;
  final void Function() Function() readAnalyticsCallback;
  final Brightness Function()? readPlatformBrightness;

  /// The facade supplies Flutter's test-aware brightness. Headless callers
  /// can use the platform dispatcher without a widget binding.
  Brightness get platformBrightness =>
      readPlatformBrightness?.call() ??
      PlatformDispatcher.instance.platformBrightness;
  final HermesMediaVaultPort? Function() readMediaVault;
  final Future<void> Function(Directory) deleteTemporaryDirectory;
  // Preserve virtual calls made by composite facade operations.
  final BackupCreateOperation createBackup;
  final BackupUploadOperation uploadBackup;
  final Future<BackupUploadReconciliationRecord?> Function(CloudProviderType)
  readUnknownUploadReconciliation;
  final BackupReconcileOperation reconcileUnknownUpload;
}
