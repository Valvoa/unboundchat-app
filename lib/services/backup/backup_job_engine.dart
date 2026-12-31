// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/theme_preference_format.dart';
import '../../core/database/database.dart';
import '../../core/database/message_portability.dart';
import '../../core/database/workspace_tool_cache.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/app_directories.dart';
import '../../features/hermes/drift_hermes_messenger_repository.dart';
import '../../features/hermes/hermes_media.dart';
import '../../features/workspace/data/workspace_storage_paths.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../retention/restored_chats_hold.dart';
import '../storage/secure_storage_service.dart';
import 'backup_encryption_service.dart';
import 'backup_file_service.dart';
import 'backup_job_context.dart';
import 'backup_models.dart';
import 'backup_retention.dart';
import 'backup_blob.dart';
import 'backup_storage_capacity.dart';
import 'backup_media_stream_codec.dart';
import 'backup_workspace_inventory.dart';
import 'backup_run_ledger.dart';
import 'backup_scheduler.dart'
    show BackupPartitionLifecycle, BackupExecutionLease;
import 'cloud_providers/cloud_provider.dart';

part 'backup_job_capture.dart';
part 'backup_job_legacy_sources.dart';
part 'backup_job_workspace_capture.dart';
part 'backup_job_upload.dart';
part 'backup_job_scheduled.dart';

/// The optional-reporting answer carried by settings backups.
///
/// Usage analytics and crash reports share [key]. Older builds also stored a
/// crash-only answer under [legacyCrashOnlyKey]; it never travels, but its
/// refusal still counts. The device-only [unconfirmedYesKey] guards a yes not
/// yet acknowledged: false records a refusal, true leaves no answer. It never
/// travels either. A refusal on either side wins, a missing answer changes
/// nothing, and a malformed local value is never replaced by a yes.
abstract final class BackupReportingChoice {
  static const key = 'analytics_enabled';
  static const legacyCrashOnlyKey = 'sentry_crash_reporting_enabled';
  // Only the consent writer can set this device-only proof. The portable
  // compatibility bit alone cannot authorize reports.
  static const explicitYesKey = 'analytics_enabled_explicit';
  static const unconfirmedYesKey = 'analytics_enabled_unconfirmed';

  /// The portable setting. Only a refusal is an answer on another device.
  static bool? exported(
    Object? combined,
    Object? unconfirmedYes,
    Object? crashOnly,
  ) {
    if (combined == false || unconfirmedYes == false || crashOnly == false) {
      return false;
    }
    if (combined == true &&
        unconfirmedYes == null &&
        (crashOnly == null || crashOnly == true)) {
      return true;
    }
    return null;
  }

  /// The value to store for [incoming], keeping the stored [local] value unless
  /// the incoming answer may replace it. [localAnswers] are every destination
  /// value that can hold a refusal, including [local] and the guard.
  static Object? merged({
    required Object? incoming,
    required Object? local,
    required Iterable<Object?> localAnswers,
  }) {
    if (incoming is! bool) return local;
    if (!incoming || localAnswers.contains(false)) return false;
    if (localAnswers.any((answer) => answer != null && answer is! bool)) {
      return local;
    }
    return true;
  }
}

/// The existing foreground entry modes intentionally retain distinct policies.
enum BackupForegroundMode { homeMobile, desktopCallback }

/// Shared foreground execution and the create/upload pipeline.
final class BackupJobEngine {
  BackupJobEngine({BackupCaptureContext? capture, BackupRunLedger? runLedger})
    : _captureContext = capture,
      _runLedger = runLedger ?? BackupRunLedger();

  static const unknownUploadReconciliationKeyPrefix =
      'backup_upload_reconciliation_v1';

  final BackupCaptureContext? _captureContext;
  final BackupRunLedger _runLedger;
  final _dispatch = HomeShellBackupDispatchAuthority();
  BackupCaptureContext get _capture => _captureContext!;
  BackupEncryptionService get _encryptionService => _capture.encryptionService;
  BackupFileService get _fileService => _capture.fileService;
  SecureStorageService get _secureStorage => _capture.secureStorage;
  BackupJobOperation _beginOperation() => _capture.beginOperation();
  void _requireCurrentOperation(BackupJobOperation operation) =>
      operation.requireCurrent();
  Future<Directory> _createOperationTempDirectory(
    BackupJobOperation operation,
    String purpose,
  ) => operation.createTempDirectory(purpose);
  Future<void> _deleteTemporaryDirectory(Directory directory) =>
      _capture.deleteTemporaryDirectory(directory);
  Future<BackupPreferenceStore> _restorePreferenceStore() =>
      _capture.preferenceStore();

  Future<void> runForeground(
    BackupJobContext context, {
    required BackupForegroundMode mode,
  }) => _dispatch.run(
    () => switch (mode) {
      BackupForegroundMode.homeMobile => _checkPendingBackupOnce(context),
      BackupForegroundMode.desktopCallback => _executeScheduledBackupOnce(
        context,
      ),
    },
  );

  BackupResult? _backupIdentityFailure(
    BackupJobOperation operation, {
    String? filePath,
    BackupManifest? manifest,
  }) {
    try {
      _requireCurrentOperation(operation);
      return null;
      // log-hygiene: ignore the returned BackupResult.failure is surfaced by the public backup operation and preserves the original message/type.
    } on BackupException catch (error) {
      return BackupResult.failure(
        error.message,
        error.type,
        filePath: filePath,
        manifest: manifest,
      );
    }
  }

  void _throwIfBackupCancelled(BackupCancellationToken? cancellationToken) {
    if (cancellationToken?.isCancellationRequested ?? false) {
      throw const BackupException(
        'Backup creation cancelled',
        BackupErrorType.cancelled,
      );
    }
  }

  BackupProgressCallback? _backupProgressCallback(
    BackupCancellationToken? cancellationToken,
    BackupProgressCallback? onProgress,
  ) {
    if (cancellationToken == null && onProgress == null) return null;
    return (progress) {
      _throwIfBackupCancelled(cancellationToken);
      onProgress?.call(progress);
      _throwIfBackupCancelled(cancellationToken);
    };
  }

  BackupResult _cancelledBackupResult() {
    return BackupResult.failure(
      'Backup creation cancelled',
      BackupErrorType.cancelled,
    );
  }

  String? _safeRestoreRelativePath(String relativePath) {
    final portable = relativePath.replaceAll('\\', '/');
    if (portable.trim().isEmpty ||
        p.posix.isAbsolute(portable) ||
        RegExp(r'^[A-Za-z]:/').hasMatch(portable)) {
      return null;
    }
    final normalized = p.posix.normalize(portable);
    final parts = p.posix.split(normalized);
    if (parts.any((part) => part == '..' || part.isEmpty || part == '.')) {
      return null;
    }
    return p.joinAll(parts);
  }
}

/// Serializes every home-shell scheduled-backup entry point.
///
/// Desktop scheduler restarts can request the same due backup concurrently;
/// all requests share the active future instead of dispatching another backup.
final class HomeShellBackupDispatchAuthority {
  Future<void>? _active;

  Future<void> run(Future<void> Function() action) {
    final active = _active;
    if (active != null) return active;

    final operation = Future<void>.sync(action);
    _active = operation;
    return operation.whenComplete(() {
      if (identical(_active, operation)) _active = null;
    });
  }
}

bool currentTransportAllowsPendingRemoteBackup({
  required List<ConnectivityResult> transports,
  required bool wifiOnly,
}) {
  final isOnline = transports.any(
    (result) => result != ConnectivityResult.none,
  );
  if (!isOnline) return false;
  return !wifiOnly || transports.contains(ConnectivityResult.wifi);
}

/// Reads a persisted remote-backup marker only after a fresh transport check
/// satisfies its policy and the captured partition is still current.
final class PendingRemoteBackupIntentGate {
  const PendingRemoteBackupIntentGate();

  Future<String?> readWhenAllowed({
    required bool hasRemoteTarget,
    required bool wifiOnly,
    required Future<List<ConnectivityResult>> Function() readTransports,
    required bool Function() isCurrent,
    required Future<String?> Function() read,
  }) async {
    if (hasRemoteTarget) {
      final transports = await readTransports();
      if (!isCurrent() ||
          !currentTransportAllowsPendingRemoteBackup(
            transports: transports,
            wifiOnly: wifiOnly,
          )) {
        return null;
      }
    }
    if (!isCurrent()) return null;
    return read();
  }
}

/// Selected backup destinations, including any that could not authenticate.
final class HomeShellScheduledBackupTargets {
  const HomeShellScheduledBackupTargets({
    required this.backupToLocal,
    required this.remoteProviders,
    required this.unavailableTargets,
  });

  final bool backupToLocal;
  final List<CloudProvider> remoteProviders;
  final Set<BackupTarget> unavailableTargets;

  bool get canExecute =>
      unavailableTargets.isEmpty &&
      (backupToLocal || remoteProviders.isNotEmpty);
}

Future<HomeShellScheduledBackupTargets> resolveHomeShellScheduledBackupTargets({
  required ScheduledBackupSettings settings,
  required BackupJobOperations backupService,
}) async {
  final backupToLocal = settings.targets.contains(BackupTarget.local);
  final remoteProviders = <CloudProvider>[];
  final unavailableTargets = <BackupTarget>{};

  Future<void> addRemote(BackupTarget target, CloudProvider provider) async {
    if (!settings.targets.contains(target)) return;
    if (await provider.isAuthenticated()) {
      remoteProviders.add(provider);
    } else {
      unavailableTargets.add(target);
    }
  }

  if (settings.targets.contains(BackupTarget.googleDrive)) {
    await addRemote(BackupTarget.googleDrive, backupService.googleDrive);
  }
  if (settings.targets.contains(BackupTarget.s3)) {
    await addRemote(BackupTarget.s3, backupService.s3);
  }
  if (settings.targets.contains(BackupTarget.networkShare)) {
    await addRemote(BackupTarget.networkShare, backupService.networkShare);
  }
  return HomeShellScheduledBackupTargets(
    backupToLocal: backupToLocal,
    remoteProviders: remoteProviders,
    unavailableTargets: unavailableTargets,
  );
}

/// A still-pending backup paired with its validated destinations.
final class HomeShellPendingBackupPreparation {
  const HomeShellPendingBackupPreparation({
    required this.pendingTimestamp,
    required this.targets,
  });

  final String pendingTimestamp;
  final HomeShellScheduledBackupTargets targets;
}

/// Resolves one pending mobile backup without consuming its durable marker.
Future<HomeShellPendingBackupPreparation?> prepareHomeShellPendingBackup({
  required ScheduledBackupSettings settings,
  required BackupJobOperations backupService,
  required Future<String?> Function() readPendingBackup,
  required Future<List<ConnectivityResult>> Function() readTransports,
  required bool Function() isCurrent,
  required Future<bool> Function(BackupResult result) publishConfirmedFailure,
  Future<void> Function(BackupRunReason reason)? recordUnreadyTarget,
  PendingRemoteBackupIntentGate pendingIntentGate =
      const PendingRemoteBackupIntentGate(),
}) async {
  final initialPendingTimestamp = await readPendingBackup();
  if (initialPendingTimestamp == null || !isCurrent()) {
    AppLogger.instance.event(
      LogEvents.backupPendingCheckObserved,
      fields: {
        'operation': LogValue.token('intent_read'),
        'entityKind': LogValue.token('pending_backup'),
        'state': LogValue.token('absent'),
      },
    );
    return null;
  }

  final hasConfiguredRemoteTarget = settings.targets.any(
    (target) => target != BackupTarget.local,
  );
  final pendingTimestamp = hasConfiguredRemoteTarget
      ? await pendingIntentGate.readWhenAllowed(
          hasRemoteTarget: true,
          wifiOnly: settings.wifiOnly,
          readTransports: readTransports,
          isCurrent: isCurrent,
          read: readPendingBackup,
        )
      : initialPendingTimestamp;
  if (pendingTimestamp == null || !isCurrent()) {
    AppLogger.instance.event(
      LogEvents.backupPendingCheckObserved,
      fields: {
        'operation': LogValue.token('intent_read'),
        'entityKind': LogValue.token('pending_backup'),
        'state': LogValue.token('absent_or_network_deferred'),
      },
    );
    return null;
  }

  late final HomeShellScheduledBackupTargets targetResolution;
  try {
    targetResolution = await resolveHomeShellScheduledBackupTargets(
      settings: settings,
      backupService: backupService,
    );
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.backupScheduledRunFailed,
      fields: {
        'operation': LogValue.token('target_resolution'),
        'entityKind': LogValue.token('backup_target'),
      },
      error: error,
      stackTrace: stackTrace,
      localErrorDetail: true,
    );
    if (!isCurrent()) return null;
    await recordUnreadyTarget?.call(BackupRunReason.destinationUnavailable);
    final errorType =
        error is BackupException &&
            error.type == BackupErrorType.cloudAuthOutcomeUnknown
        ? BackupErrorType.cloudAuthOutcomeUnknown
        : BackupErrorType.cloudAuthFailed;
    await publishConfirmedFailure(
      BackupResult.failure(
        'A selected backup destination is unavailable',
        errorType,
      ),
    );
    return null;
  }
  if (!isCurrent()) return null;

  AppLogger.instance.event(
    LogEvents.backupPendingCheckObserved,
    fields: {
      'operation': LogValue.token('target_resolution'),
      'entityKind': LogValue.token('backup_target'),
      'local': LogValue.flag(targetResolution.backupToLocal),
      'googleDrive': LogValue.flag(
        settings.targets.contains(BackupTarget.googleDrive),
      ),
      's3': LogValue.flag(settings.targets.contains(BackupTarget.s3)),
      'networkShare': LogValue.flag(
        settings.targets.contains(BackupTarget.networkShare),
      ),
    },
  );

  for (final unavailableTarget in targetResolution.unavailableTargets) {
    final provider = switch (unavailableTarget) {
      BackupTarget.googleDrive => 'google_drive',
      BackupTarget.s3 => 's3',
      BackupTarget.networkShare => 'network_share',
      BackupTarget.local => 'local',
    };
    AppLogger.instance.event(
      LogEvents.backupProviderConfigDegraded,
      fields: {
        'provider': LogValue.token(provider),
        'reason': LogValue.token('unavailable'),
        'fallback': LogValue.token('none'),
      },
    );
  }
  if (!targetResolution.canExecute) {
    await recordUnreadyTarget?.call(BackupRunReason.destinationUnavailable);
    await publishConfirmedFailure(
      BackupResult.failure(
        'A selected backup destination is unavailable',
        BackupErrorType.cloudAuthFailed,
      ),
    );
    return null;
  }

  return HomeShellPendingBackupPreparation(
    pendingTimestamp: pendingTimestamp,
    targets: targetResolution,
  );
}
