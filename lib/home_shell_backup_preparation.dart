// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' as io;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/errors/exceptions.dart';
import 'features/settings/data/providers/settings_backup_controller.dart';
import 'features/settings/presentation/providers/backup_provider.dart';
import 'services/backup/backup_job_engine.dart' as engine;
import 'services/backup/backup_models.dart';
import 'services/backup/backup_service.dart';
import 'services/logging/app_logger.dart';
import 'services/logging/failure_diagnosis.dart';
import 'services/logging/log_events.dart';
import 'services/logging/log_fields.dart';

export 'services/backup/backup_job_engine.dart'
    show
        HomeShellBackupDispatchAuthority,
        PendingRemoteBackupIntentGate,
        HomeShellScheduledBackupTargets,
        HomeShellPendingBackupPreparation,
        currentTransportAllowsPendingRemoteBackup;

Future<engine.HomeShellScheduledBackupTargets>
resolveHomeShellScheduledBackupTargets({
  required ScheduledBackupSettings settings,
  required BackupService backupService,
}) => engine.resolveHomeShellScheduledBackupTargets(
  settings: settings,
  backupService: BackupFacadeJobOperations(backupService),
);

Future<engine.HomeShellPendingBackupPreparation?>
prepareHomeShellPendingBackup({
  required ScheduledBackupSettings settings,
  required BackupService backupService,
  required Future<String?> Function() readPendingBackup,
  required Future<List<ConnectivityResult>> Function() readTransports,
  required bool Function() isCurrent,
  required Future<bool> Function(BackupResult) publishConfirmedFailure,
  engine.PendingRemoteBackupIntentGate pendingIntentGate =
      const engine.PendingRemoteBackupIntentGate(),
}) => engine.prepareHomeShellPendingBackup(
  settings: settings,
  backupService: BackupFacadeJobOperations(backupService),
  readPendingBackup: readPendingBackup,
  readTransports: readTransports,
  isCurrent: isCurrent,
  publishConfirmedFailure: publishConfirmedFailure,
  pendingIntentGate: pendingIntentGate,
);

/// Resume and startup share one dispatch owner; refresh the foreground cache
/// before reading markers written by WorkManager's separate isolate.
Future<void> checkHomeShellMobileBackup({
  bool? isMobile,
  required engine.HomeShellBackupDispatchAuthority dispatch,
  required bool Function() isCurrent,
  required Future<void> Function() checkPendingBackup,
}) {
  // Desktop due evaluation belongs exclusively to its scheduler callback.
  final mobile =
      isMobile ??
      !(io.Platform.isWindows || io.Platform.isMacOS || io.Platform.isLinux);
  if (!mobile || !isCurrent()) return Future<void>.value();
  return dispatch.run(() async {
    if (!isCurrent()) return;
    final watch = Stopwatch()..start();
    final operationId = identityHashCode(watch);
    AppLogger.instance.event(
      LogEvents.backupPendingCheckObserved,
      fields: {
        'phase': LogValue.token('refresh_pending_preferences'),
        'state': LogValue.token('started'),
        'operationId': LogValue.count(operationId),
      },
    );
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.reload();
      if (isCurrent()) await checkPendingBackup();
      AppLogger.instance.event(
        LogEvents.backupPendingCheckObserved,
        fields: {
          'phase': LogValue.token('refresh_pending_preferences'),
          'state': LogValue.token(isCurrent() ? 'settled' : 'cancelled'),
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        failureIsTimedOut(error)
            ? LogEvents.backupAsyncOperationTimedOut
            : LogEvents.backupScheduledRunFailed,
        fields: {
          'phase': LogValue.token('refresh_pending_preferences'),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.asyncReadFailed,
          ),
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  });
}

/// Backup dispatch must not wait for subscription or relay network recovery.
Future<void> resumeHomeShellServices({
  required bool Function() isCurrent,
  required Future<void> Function() checkPendingBackup,
  required Future<void> Function() resumeServices,
}) async {
  if (!isCurrent()) return;
  unawaited(checkPendingBackup());
  await resumeServices();
}

/// Keeps the shell's provider binding beside its other backup adapters.
Future<void> runHomeShellForegroundBackup({
  required WidgetRef ref,
  required engine.BackupJobEngine engine,
  required BackupCallerLifetime lifetime,
  required BackupForegroundMode mode,
}) => ref
    .read(settingsBackupControllerProvider)
    .runForegroundBackup(
      engine: engine,
      lifetime: lifetime,
      hooks: ref.read(foregroundBackupHooksProvider),
      mode: mode,
    );
