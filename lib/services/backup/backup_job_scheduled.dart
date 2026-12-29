// SPDX-License-Identifier: MIT
part of 'backup_job_engine.dart';

extension BackupJobScheduled on BackupJobEngine {
  Future<void> _executeScheduledBackupOnce(BackupJobContext context) async {
    final identity = context.identity;
    if (!context.isReadyPartition()) return;
    final lifecycle = context.readLifecycle();
    final lease = lifecycle.begin(identity);
    if (lease == null) return;

    bool completionIsCurrent() =>
        context.lifetime.isAlive &&
        context.isReadyPartition() &&
        lifecycle.isCurrent(lease, context.readIdentity());

    try {
      if (!context.hasEntitlement()) {
        AppLogger.instance.event(
          LogEvents.backupScheduledResultDegraded,
          fields: {
            'operation': LogValue.token('scheduled_execution'),
            'entityKind': LogValue.token('backup'),
            'reason': LogValue.token('pro_access_inactive'),
          },
        );
        await context.hooks.disableSchedule();
        final settings = context.hooks.readSettings();
        await _runLedger.record(
          identity: identity,
          window: backupRunWindow(settings, DateTime.now()),
          targets: settings.targets,
          state: BackupRunState.deferred,
          reason: BackupRunReason.entitlementInactive,
        );
        return;
      }

      final settings = context.hooks.readSettings();
      final window = backupRunWindow(settings, DateTime.now());
      if (settings.targets.isNotEmpty) {
        await _runLedger.record(
          identity: identity,
          window: window,
          targets: settings.targets,
          state: BackupRunState.scheduled,
        );
      }

      final encryptionNotifier = context.hooks.readEncryption();
      await encryptionNotifier.waitForResolution();
      final encryptionState = encryptionNotifier.readState();

      // Only run backup if encryption is enabled and we have a key
      if (!encryptionState.isEncryptionEnabled ||
          !encryptionState.hasEncryptionKey) {
        await _runLedger.record(
          identity: identity,
          window: window,
          targets: settings.targets,
          state: BackupRunState.deferred,
          reason: !encryptionState.isEncryptionEnabled
              ? BackupRunReason.encryptionDisabled
              : BackupRunReason.keyLocked,
        );
        AppLogger.instance.event(
          LogEvents.backupScheduledResultDegraded,
          fields: {
            'operation': LogValue.token('scheduled_execution'),
            'entityKind': LogValue.token('backup'),
            'reason': LogValue.token('encryption_not_configured'),
          },
        );
        return;
      }

      final keyMaterial = await encryptionNotifier.getEncryptionKey();

      if (keyMaterial == null || !completionIsCurrent()) {
        if (keyMaterial == null) {
          await _runLedger.record(
            identity: identity,
            window: window,
            targets: settings.targets,
            state: BackupRunState.deferred,
            reason: BackupRunReason.keyLocked,
          );
          AppLogger.instance.event(
            LogEvents.backupScheduledResultDegraded,
            fields: {
              'operation': LogValue.token('scheduled_execution'),
              'entityKind': LogValue.token('backup'),
              'reason': LogValue.token('security_key_unavailable'),
            },
          );
        }
        return;
      }

      final scheduler = context.readScheduler();
      final executed = await scheduler.execute!(
        keyMaterial: keyMaterial,
        completionIsCurrent: completionIsCurrent,
        onConfirmedFailure: (result) async {
          final committed = await _commitIfCurrent(
            context,
            lifecycle,
            lease: lease,
            commit: (capturedIdentity) async {
              await context.hooks.publishFailure(capturedIdentity, result);
            },
          );
          if (committed) {
            context.hooks.invalidateComprehensive();
          }
        },
      );

      if (executed && completionIsCurrent()) {
        AppLogger.instance.event(
          LogEvents.backupScheduledRunOk,
          fields: {
            'operation': LogValue.token('scheduler_callback'),
            'entityKind': LogValue.token('backup'),
          },
        );
        context.hooks.invalidateComprehensive();
      }
    } on BackupRunLockBusy {
      AppLogger.instance.event(
        LogEvents.backupScheduledResultDegraded,
        fields: {
          'operation': LogValue.token('scheduler_callback'),
          'reason': LogValue.token('claim_busy'),
        },
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupScheduledRunFailed,
        fields: {
          'operation': LogValue.token('scheduler_callback'),
          'entityKind': LogValue.token('backup'),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    } finally {
      lifecycle.complete(lease);
    }
  }

  Future<void> _checkPendingBackupOnce(BackupJobContext context) async {
    final identity = context.identity;
    if (!context.isReadyPartition()) return;
    final lifecycle = context.readLifecycle();
    final lease = lifecycle.begin(identity);
    if (lease == null) return;
    BackupRunClaim? runClaim;

    bool completionIsCurrent() =>
        context.lifetime.isAlive &&
        context.isReadyPartition() &&
        lifecycle.isCurrent(lease, context.readIdentity());

    try {
      AppLogger.instance.event(
        LogEvents.backupPendingCheckObserved,
        fields: {
          'operation': LogValue.token('check'),
          'entityKind': LogValue.token('pending_backup'),
          'state': LogValue.token('started'),
        },
      );

      if (!context.hasEntitlement()) {
        AppLogger.instance.event(
          LogEvents.backupScheduledResultDegraded,
          fields: {
            'operation': LogValue.token('pending_execution'),
            'entityKind': LogValue.token('pending_backup'),
            'reason': LogValue.token('pro_access_inactive'),
          },
        );
        await context.hooks.disableSchedule();
        final pending = await context.readScheduler().readPendingBackup();
        if (pending != null) {
          await _runLedger.record(
            identity: identity,
            window: pending,
            targets: context.hooks.readSettings().targets,
            state: BackupRunState.deferred,
            reason: BackupRunReason.entitlementInactive,
          );
        }
        return;
      }

      final scheduler = context.readScheduler();
      final pendingAtStart = await scheduler.readPendingBackup();
      if (pendingAtStart == null || !completionIsCurrent()) {
        AppLogger.instance.event(
          LogEvents.backupPendingCheckObserved,
          fields: {
            'operation': LogValue.token('intent_read'),
            'entityKind': LogValue.token('pending_backup'),
            'state': LogValue.token('absent'),
          },
        );
        return;
      }

      // A marker is executable only while its schedule is still due. Clear
      // only the exact stale marker so newer work survives a delayed check.
      if (!await scheduler.shouldRunBackup()) {
        if (!completionIsCurrent()) return;
        await scheduler.completePendingBackup(pendingAtStart);
        AppLogger.instance.event(
          LogEvents.backupPendingCheckObserved,
          fields: {
            'operation': LogValue.token('check'),
            'entityKind': LogValue.token('pending_backup'),
            'state': LogValue.token('not_due'),
          },
        );
        return;
      }

      final encryptionNotifier = context.hooks.readEncryption();
      await encryptionNotifier.waitForResolution();
      final encryptionState = encryptionNotifier.readState();

      if (!completionIsCurrent()) return;

      AppLogger.instance.event(
        LogEvents.backupPendingEncryptionObserved,
        fields: {
          'enabled': LogValue.flag(encryptionState.isEncryptionEnabled),
          'hasKey': LogValue.flag(encryptionState.hasEncryptionKey),
          'loading': LogValue.flag(encryptionState.isLoading),
        },
      );

      // Only run pending backup if encryption is enabled and we have a key
      if (!encryptionState.isEncryptionEnabled) {
        await _runLedger.record(
          identity: identity,
          window: pendingAtStart,
          targets: context.hooks.readSettings().targets,
          state: BackupRunState.deferred,
          reason: BackupRunReason.encryptionDisabled,
        );
        AppLogger.instance.event(
          LogEvents.backupPendingCheckObserved,
          fields: {
            'operation': LogValue.token('pending_execution'),
            'entityKind': LogValue.token('pending_backup'),
            'state': LogValue.token('encryption_disabled'),
          },
        );
        return;
      }

      if (!encryptionState.hasEncryptionKey) {
        await _runLedger.record(
          identity: identity,
          window: pendingAtStart,
          targets: context.hooks.readSettings().targets,
          state: BackupRunState.deferred,
          reason: BackupRunReason.keyLocked,
        );
        AppLogger.instance.event(
          LogEvents.backupPendingCheckObserved,
          fields: {
            'operation': LogValue.token('pending_execution'),
            'entityKind': LogValue.token('pending_backup'),
            'state': LogValue.token('encryption_key_absent'),
          },
        );
        return;
      }

      final keyMaterial = await encryptionNotifier.getEncryptionKey();

      if (keyMaterial == null) {
        await _runLedger.record(
          identity: identity,
          window: pendingAtStart,
          targets: context.hooks.readSettings().targets,
          state: BackupRunState.deferred,
          reason: BackupRunReason.keyLocked,
        );
        AppLogger.instance.event(
          LogEvents.backupScheduledResultDegraded,
          fields: {
            'operation': LogValue.token('pending_execution'),
            'entityKind': LogValue.token('pending_backup'),
            'reason': LogValue.token('security_key_unavailable'),
          },
        );
        return;
      }

      final settings = context.hooks.readSettings();
      final backupService = context.readOperations();
      final preparation = await prepareHomeShellPendingBackup(
        settings: settings,
        backupService: backupService,
        readPendingBackup: scheduler.readPendingBackup,
        readTransports: context.readTransports,
        isCurrent: completionIsCurrent,
        pendingIntentGate: const PendingRemoteBackupIntentGate(),
        recordUnreadyTarget: (reason) => _runLedger.record(
          identity: identity,
          window: pendingAtStart,
          targets: settings.targets,
          state: BackupRunState.failed,
          reason: reason,
        ),
        publishConfirmedFailure: (result) async {
          final committed = await _commitIfCurrent(
            context,
            lifecycle,
            lease: lease,
            commit: (capturedIdentity) async {
              await context.hooks.publishFailure(capturedIdentity, result);
            },
          );
          if (committed) {
            context.hooks.invalidateComprehensive();
          }
          return committed;
        },
      );
      if (preparation == null || !completionIsCurrent()) {
        if (completionIsCurrent() &&
            settings.targets.any((target) => target != BackupTarget.local) &&
            await scheduler.readPendingBackup() == pendingAtStart) {
          final transports = await context.readTransports();
          if (!currentTransportAllowsPendingRemoteBackup(
            transports: transports,
            wifiOnly: settings.wifiOnly,
          )) {
            await _runLedger.record(
              identity: identity,
              window: pendingAtStart,
              targets: settings.targets,
              state: BackupRunState.deferred,
              reason: BackupRunReason.networkUnavailable,
            );
          }
        }
        return;
      }

      final targetResolution = preparation.targets;
      final pendingTimestamp = preparation.pendingTimestamp;

      runClaim = await _runLedger.claim(
        identity: identity,
        window: pendingTimestamp,
        targets: settings.targets,
      );
      if (runClaim == null) return;
      if (!await scheduler.shouldRunBackup()) {
        await scheduler.completePendingBackup(pendingTimestamp);
        await runClaim.finish(
          BackupRunState.deferred,
          reason: BackupRunReason.alreadySatisfied,
        );
        runClaim = null;
        return;
      }

      final remoteProviders = targetResolution.remoteProviders;

      late final BackupResult result;

      // Execute backup based on targets
      if (remoteProviders.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.backupScheduledRunStarted,
          fields: {
            'operation': LogValue.token('pending_execution'),
            'entityKind': LogValue.token('backup'),
            'mode': LogValue.token('remote'),
            'providerCount': LogValue.count(remoteProviders.length),
          },
        );
        result = await _runLedger.runClaimed(
          runClaim,
          () => backupService.createAndUploadBackupToProviders(
            keyMaterial: keyMaterial,
            providers: remoteProviders,
            keepLocal: targetResolution.backupToLocal,
          ),
        );
      } else {
        // Local only (default)
        AppLogger.instance.event(
          LogEvents.backupScheduledRunStarted,
          fields: {
            'operation': LogValue.token('pending_execution'),
            'entityKind': LogValue.token('backup'),
            'mode': LogValue.token('local'),
            'providerCount': LogValue.count(0),
          },
        );
        result = await _runLedger.runClaimed(
          runClaim,
          () => backupService.createBackup(
            keyMaterial: keyMaterial,
            options: const BackupOptions(
              includeApiKeys: true,
              includeAttachments: true,
              includeSettings: true,
            ),
          ),
        );
      }

      if (!completionIsCurrent()) return;
      final completedResult = result;

      // Update backup info
      if (completedResult.success) {
        if (!await scheduler.completePendingBackup(pendingTimestamp)) return;
        AppLogger.instance.event(
          LogEvents.backupScheduledRunOk,
          fields: {
            'operation': LogValue.token('pending_execution'),
            'entityKind': LogValue.token('backup'),
            'hasLocalFile': LogValue.flag(completedResult.filePath != null),
            'confirmedTargets': LogValue.count(
              completedResult.confirmedTargets.length,
            ),
          },
        );

        // Build the requested set only as a compatibility fallback for a
        // successful result that carries no concrete destination evidence.
        final requestedTargets = <BackupTarget>{};
        requestedTargets.addAll(settings.targets);
        final confirmedTargets = completedResult.confirmedTargets;
        final completedTargets = confirmedTargets.isEmpty
            ? requestedTargets
            : confirmedTargets;

        // Get file size
        int? fileSize;
        if (completedResult.filePath != null) {
          try {
            final file = File(completedResult.filePath!);
            if (await file.exists()) {
              fileSize = await file.length();
            }
          } catch (e) {
            // File stat is informational only — don't block backup info.
            AppLogger.instance.event(
              LogEvents.backupScheduledFileStatTrace,
              fields: {
                'operation': LogValue.token('size_read'),
                'entityKind': LogValue.token('backup_file'),
              },
              error: e,
            );
          }
        }

        // Update comprehensive backup info
        // This writes to 'last_backup_timestamp' which is the single source of truth
        // shared with BackupScheduler.getLastAutoBackupTime()
        final committed = await _commitIfCurrent(
          context,
          lifecycle,
          lease: lease,
          commit: (capturedIdentity) => context.hooks.publishSuccess(
            capturedIdentity,
            LastBackupInfo(
              lastBackupTime:
                  completedResult.backupContentCreatedAt ?? DateTime.now(),
              lastBackupSizeBytes: fileSize,
              lastBackupFileName:
                  completedResult.filePath?.split('/').last ??
                  completedResult.filePath?.split('\\').last,
              wasSuccessful: true,
              lastTargets: completedTargets,
            ),
          ),
        );
        if (!committed) return;

        await runClaim.finish(BackupRunState.verified);
        runClaim = null;

        // Refresh providers
        context.hooks.invalidateComprehensive();
        context.hooks.invalidateLocal();
        if (settings.targets.contains(BackupTarget.googleDrive)) {
          context.hooks.invalidateCloud(CloudProviderType.googleDrive);
        }
        if (settings.targets.contains(BackupTarget.s3)) {
          context.hooks.invalidateCloud(CloudProviderType.s3);
        }
        if (settings.targets.contains(BackupTarget.networkShare)) {
          context.hooks.invalidateCloud(CloudProviderType.networkShare);
        }

        try {
          await _cleanupScheduledBackupTargets(
            identity: identity,
            backupService: backupService,
            keepCount: settings.keepBackupCount,
            backupToLocal: targetResolution.backupToLocal,
            remoteProviders: remoteProviders,
          );
        } catch (e) {
          AppLogger.instance.event(
            LogEvents.backupRetentionDegraded,
            fields: {
              'operation': LogValue.token('scheduled_cleanup'),
              'entityKind': LogValue.token('backup'),
            },
            error: e,
          );
        }
      } else {
        await runClaim.finish(
          completedResult.hasUnknownUploadOutcome
              ? BackupRunState.unknown
              : BackupRunState.failed,
          reason: _runFailureReason(completedResult),
        );
        runClaim = null;
        AppLogger.instance.event(
          LogEvents.backupScheduledResultDegraded,
          fields: {
            'operation': LogValue.token('pending_execution'),
            'entityKind': LogValue.token('backup'),
            'unknownOutcome': LogValue.flag(
              completedResult.hasUnknownUploadOutcome,
            ),
          },
        );

        if (!completedResult.hasUnknownUploadOutcome) {
          // Keep the established completed-failure behavior for outcomes the
          // provider has definitively rejected.
          final committed = await _commitIfCurrent(
            context,
            lifecycle,
            lease: lease,
            commit: (capturedIdentity) async {
              await context.hooks.publishFailure(
                capturedIdentity,
                completedResult,
              );
            },
          );
          if (!committed) return;

          context.hooks.invalidateComprehensive();
        }
      }
    } on BackupRunLockBusy {
      AppLogger.instance.event(
        LogEvents.backupScheduledResultDegraded,
        fields: {
          'operation': LogValue.token('pending_execution'),
          'reason': LogValue.token('claim_busy'),
        },
      );
    } catch (e, stackTrace) {
      if (runClaim != null) {
        await runClaim.finish(
          BackupRunState.failed,
          reason: BackupRunReason.backupFailed,
        );
        runClaim = null;
      }
      AppLogger.instance.event(
        LogEvents.backupScheduledRunFailed,
        fields: {
          'operation': LogValue.token('pending_execution'),
          'entityKind': LogValue.token('pending_backup'),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    } finally {
      await runClaim?.close();
      lifecycle.complete(lease);
    }
  }

  Future<void> _cleanupScheduledBackupTargets({
    required LocalDataIdentity identity,
    required BackupJobOperations backupService,
    required int keepCount,
    required bool backupToLocal,
    required List<CloudProvider> remoteProviders,
  }) async {
    if (backupToLocal) {
      await backupService.cleanupLocal(keepCount);
    }
    for (final provider in remoteProviders) {
      final backups = await BackupFileService.ownedCloudBackups(
        await provider.listBackups(),
        identity: identity,
      );
      if (backups.length <= keepCount) continue;
      for (var i = keepCount; i < backups.length; i++) {
        await provider.deleteBackup(backups[i].id);
      }
    }
  }

  Future<bool> _commitIfCurrent(
    BackupJobContext context,
    BackupPartitionLifecycle lifecycle, {
    required BackupExecutionLease lease,
    required Future<void> Function(LocalDataIdentity) commit,
  }) {
    if (!context.lifetime.isAlive) return Future.value(false);
    return lifecycle.commitIfCurrent(
      lease: lease,
      activeIdentity: context.readIdentity(),
      commit: commit,
    );
  }

  Future<bool> executeMobileCompatibility({
    required BackupEncryptionKeyMaterial keyMaterial,
    required BackupJobOperations backupService,
    required LocalDataIdentity identity,
    required Future<bool> Function() shouldRunBackup,
    required Future<ScheduledBackupSettings> Function() getSettings,
    required Future<bool> Function(String) completePendingBackup,
    required Future<void> Function(DateTime) updateLastBackupTime,
    void Function(BackupProgress)? onProgress,
    bool Function()? completionIsCurrent,
    Future<void> Function(BackupResult result)? onConfirmedFailure,
  }) async {
    String key(String value) => localDataPreferenceKey(identity, value);
    final prefs = await SharedPreferences.getInstance();
    final pendingBackup = prefs.getString(key('pending_scheduled_backup'));

    AppLogger.instance.event(
      LogEvents.backupPendingCheckObserved,
      fields: {
        'platform': LogValue.token('mobile'),
        'present': LogValue.flag(pendingBackup != null),
      },
    );

    if (pendingBackup == null) {
      AppLogger.instance.event(
        LogEvents.backupPendingCheckObserved,
        fields: {
          'platform': LogValue.token('mobile'),
          'phase': LogValue.token('none'),
        },
      );
      return false;
    }

    // Check if backup is actually due (prevents running after app update if already backed up)
    final shouldRun = await shouldRunBackup();
    if (!shouldRun) {
      // Clear the flag but don't run backup - it was already completed
      await prefs.remove(key('pending_scheduled_backup'));
      AppLogger.instance.event(
        LogEvents.backupPendingCheckObserved,
        fields: {
          'platform': LogValue.token('mobile'),
          'phase': LogValue.token('not_due'),
        },
      );
      return false;
    }

    BackupRunClaim? runClaim;
    try {
      final settings = await _resolveScheduledSettings(
        await getSettings(),
        backupService,
      );
      await _runLedger.record(
        identity: identity,
        window: pendingBackup,
        targets: settings.targets,
        state: BackupRunState.scheduled,
      );
      runClaim = await _runLedger.claim(
        identity: identity,
        window: pendingBackup,
        targets: settings.targets,
      );
      if (runClaim == null) return false;
      if (!await shouldRunBackup()) {
        await completePendingBackup(pendingBackup);
        await runClaim.finish(
          BackupRunState.deferred,
          reason: BackupRunReason.alreadySatisfied,
        );
        runClaim = null;
        return false;
      }
      AppLogger.instance.event(
        LogEvents.backupScheduledRunStarted,
        fields: {'platform': LogValue.token('mobile')},
      );

      // Read custom backup path from SharedPreferences
      final customPath = prefs.getString(key('custom_backup_path'));

      final result = await _runLedger.runClaimed(
        runClaim,
        () => _executeScheduledBackupForSettings(
          settings: settings,
          keyMaterial: keyMaterial,
          backupService: backupService,
          customPath: customPath,
          onProgress: onProgress,
        ),
      );

      if (completionIsCurrent != null && !completionIsCurrent()) {
        AppLogger.instance.event(
          LogEvents.backupStaleCompletionObserved,
          fields: {'platform': LogValue.token('mobile')},
        );
        return false;
      }

      if (result.success) {
        if (!await completePendingBackup(pendingBackup)) return false;
        await updateLastBackupTime(
          result.backupContentCreatedAt ?? DateTime.now(),
        );
        await runClaim.finish(BackupRunState.verified);
        runClaim = null;

        // Clean up old backups based on retention policy
        try {
          final settings = await _resolveScheduledSettings(
            await getSettings(),
            backupService,
          );
          await _cleanupBackupsForSettings(
            identity: identity,
            settings: settings,
            backupService: backupService,
          );
          AppLogger.instance.event(
            LogEvents.backupRetentionOk,
            fields: {
              'platform': LogValue.token('mobile'),
              'keepCount': LogValue.count(settings.keepBackupCount),
            },
          );
        } catch (e) {
          AppLogger.instance.event(
            LogEvents.backupRetentionDegraded,
            fields: {'platform': LogValue.token('mobile')},
            error: e,
            localErrorDetail: true,
          );
          // Continue - backup was still successful
        }

        AppLogger.instance.event(
          LogEvents.backupScheduledRunOk,
          fields: {'platform': LogValue.token('mobile')},
        );
        return true;
      } else {
        await runClaim.finish(
          result.hasUnknownUploadOutcome
              ? BackupRunState.unknown
              : BackupRunState.failed,
          reason: _runFailureReason(result),
        );
        runClaim = null;
        AppLogger.instance.event(
          LogEvents.backupScheduledResultDegraded,
          fields: {'platform': LogValue.token('mobile')},
        );
        if (!result.hasUnknownUploadOutcome) {
          await onConfirmedFailure?.call(result);
        }
        return false;
      }
    } on BackupRunLockBusy {
      AppLogger.instance.event(
        LogEvents.backupScheduledResultDegraded,
        fields: {
          'platform': LogValue.token('mobile'),
          'reason': LogValue.token('claim_busy'),
        },
      );
      return false;
    } catch (e, stackTrace) {
      if (runClaim != null) {
        await runClaim.finish(
          BackupRunState.failed,
          reason: BackupRunReason.backupFailed,
        );
        runClaim = null;
      }
      AppLogger.instance.event(
        LogEvents.backupScheduledRunFailed,
        fields: {'platform': LogValue.token('mobile')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return false;
    } finally {
      await runClaim?.close();
    }
  }

  Future<bool> executeDesktopCompatibility({
    required BackupEncryptionKeyMaterial keyMaterial,
    required BackupJobOperations backupService,
    required LocalDataIdentity identity,
    required Future<bool> Function() shouldRunBackup,
    required Future<ScheduledBackupSettings> Function() getSettings,
    required Future<bool> Function(String) completePendingBackup,
    required Future<void> Function(DateTime) updateLastBackupTime,
    void Function(BackupProgress)? onProgress,
    bool Function()? completionIsCurrent,
    Future<void> Function(BackupResult result)? onConfirmedFailure,
  }) async {
    String key(String value) => localDataPreferenceKey(identity, value);
    // Desktop: Check if backup is due based on settings and last backup time
    final shouldRun = await shouldRunBackup();
    if (!shouldRun) {
      return false;
    }

    BackupRunClaim? runClaim;
    try {
      final settings = await _resolveScheduledSettings(
        await getSettings(),
        backupService,
      );
      final window = backupRunWindow(settings, DateTime.now());
      await _runLedger.record(
        identity: identity,
        window: window,
        targets: settings.targets,
        state: BackupRunState.scheduled,
      );
      runClaim = await _runLedger.claim(
        identity: identity,
        window: window,
        targets: settings.targets,
      );
      if (runClaim == null) return false;
      if (!await shouldRunBackup()) {
        await runClaim.finish(
          BackupRunState.deferred,
          reason: BackupRunReason.alreadySatisfied,
        );
        runClaim = null;
        return false;
      }
      AppLogger.instance.event(
        LogEvents.backupScheduledRunStarted,
        fields: {'platform': LogValue.token('desktop')},
      );

      // Read custom backup path from SharedPreferences
      final prefs = await SharedPreferences.getInstance();
      final customPath = prefs.getString(key('custom_backup_path'));

      final result = await _runLedger.runClaimed(
        runClaim,
        () => _executeScheduledBackupForSettings(
          settings: settings,
          keyMaterial: keyMaterial,
          backupService: backupService,
          customPath: customPath,
          onProgress: onProgress,
        ),
      );

      if (completionIsCurrent != null && !completionIsCurrent()) {
        AppLogger.instance.event(
          LogEvents.backupStaleCompletionObserved,
          fields: {'platform': LogValue.token('desktop')},
        );
        return false;
      }

      if (result.success) {
        await updateLastBackupTime(
          result.backupContentCreatedAt ?? DateTime.now(),
        );
        await runClaim.finish(BackupRunState.verified);
        runClaim = null;

        // Clean up old backups based on retention policy
        try {
          final settings = await _resolveScheduledSettings(
            await getSettings(),
            backupService,
          );
          await _cleanupBackupsForSettings(
            identity: identity,
            settings: settings,
            backupService: backupService,
          );
          AppLogger.instance.event(
            LogEvents.backupRetentionOk,
            fields: {
              'platform': LogValue.token('desktop'),
              'keepCount': LogValue.count(settings.keepBackupCount),
            },
          );
        } catch (e) {
          AppLogger.instance.event(
            LogEvents.backupRetentionDegraded,
            fields: {'platform': LogValue.token('desktop')},
            error: e,
            localErrorDetail: true,
          );
          // Continue - backup was still successful
        }

        AppLogger.instance.event(
          LogEvents.backupScheduledRunOk,
          fields: {'platform': LogValue.token('desktop')},
        );
        return true;
      } else {
        await runClaim.finish(
          result.hasUnknownUploadOutcome
              ? BackupRunState.unknown
              : BackupRunState.failed,
          reason: _runFailureReason(result),
        );
        runClaim = null;
        AppLogger.instance.event(
          LogEvents.backupScheduledResultDegraded,
          fields: {'platform': LogValue.token('desktop')},
        );
        if (!result.hasUnknownUploadOutcome) {
          await onConfirmedFailure?.call(result);
        }
        return false;
      }
    } on BackupRunLockBusy {
      AppLogger.instance.event(
        LogEvents.backupScheduledResultDegraded,
        fields: {
          'platform': LogValue.token('desktop'),
          'reason': LogValue.token('claim_busy'),
        },
      );
      return false;
    } catch (e, stackTrace) {
      if (runClaim != null) {
        await runClaim.finish(
          BackupRunState.failed,
          reason: BackupRunReason.backupFailed,
        );
        runClaim = null;
      }
      AppLogger.instance.event(
        LogEvents.backupScheduledRunFailed,
        fields: {'platform': LogValue.token('desktop')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return false;
    } finally {
      await runClaim?.close();
    }
  }

  BackupRunReason _runFailureReason(BackupResult result) {
    if (result.hasUnknownUploadOutcome) {
      return BackupRunReason.uploadOutcomeUnknown;
    }
    if (result.errorType == BackupErrorType.cloudAuthFailed) {
      return BackupRunReason.destinationUnavailable;
    }
    return BackupRunReason.backupFailed;
  }

  Future<ScheduledBackupSettings> _resolveScheduledSettings(
    ScheduledBackupSettings settings,
    BackupJobOperations backupService,
  ) async => settings.effectiveFor({
    BackupTarget.local,
    if (settings.implicitGoogleDrive &&
        (Platform.isAndroid || Platform.isIOS) &&
        await backupService.googleDrive.isAuthenticated())
      BackupTarget.googleDrive,
  });

  Future<BackupResult> _executeScheduledBackupForSettings({
    required ScheduledBackupSettings settings,
    required BackupEncryptionKeyMaterial keyMaterial,
    required BackupJobOperations backupService,
    required String? customPath,
    void Function(BackupProgress)? onProgress,
  }) async {
    settings = await _resolveScheduledSettings(settings, backupService);
    final providers = <CloudProvider>[];
    var hasUnavailableDestination = false;
    if (settings.backupToGoogleDrive) {
      final provider = backupService.googleDrive;
      if (await provider.isAuthenticated()) {
        providers.add(provider);
      } else {
        hasUnavailableDestination = true;
      }
    }
    if (settings.backupToS3) {
      final provider = backupService.s3;
      if (await provider.isAuthenticated()) {
        providers.add(provider);
      } else {
        hasUnavailableDestination = true;
      }
    }
    if (settings.backupToNetworkShare) {
      final provider = backupService.networkShare;
      if (await provider.isAuthenticated()) {
        providers.add(provider);
      } else {
        hasUnavailableDestination = true;
      }
    }

    if (hasUnavailableDestination) {
      return BackupResult.failure(
        'A selected backup destination is unavailable',
        BackupErrorType.cloudAuthFailed,
      );
    }

    if (providers.isNotEmpty) {
      final result = await backupService.createAndUploadBackupToProviders(
        keyMaterial: keyMaterial,
        providers: providers,
        options: const BackupOptions(
          includeApiKeys: true,
          includeAttachments: true,
          includeSettings: true,
        ),
        customPath: customPath,
        onProgress: onProgress,
        keepLocal: settings.backupToLocal,
      );
      return result;
    }

    if (settings.backupToLocal) {
      return backupService.createBackup(
        keyMaterial: keyMaterial,
        options: const BackupOptions(
          includeApiKeys: true,
          includeAttachments: true,
          includeSettings: true,
        ),
        onProgress: onProgress,
        customPath: customPath,
      );
    }

    return BackupResult.failure(
      'No backup destination is selected',
      BackupErrorType.cloudUploadFailed,
    );
  }

  Future<void> _cleanupBackupsForSettings({
    required LocalDataIdentity identity,
    required ScheduledBackupSettings settings,
    required BackupJobOperations backupService,
  }) async {
    if (settings.backupToLocal) {
      await backupService.cleanupLocal(settings.keepBackupCount);
    }
    if (settings.backupToGoogleDrive &&
        await backupService.googleDrive.isAuthenticated()) {
      await backupService.cleanupGoogleDrive(settings.keepBackupCount);
    }
    if (settings.backupToS3 && await backupService.s3.isAuthenticated()) {
      await _cleanupProviderBackups(
        backupService.s3,
        settings.keepBackupCount,
        identity,
      );
    }
    if (settings.backupToNetworkShare &&
        await backupService.networkShare.isAuthenticated()) {
      await _cleanupProviderBackups(
        backupService.networkShare,
        settings.keepBackupCount,
        identity,
      );
    }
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

  /// Platform-abstract interface for triggering scheduled backups.
  ///
  /// Two concrete implementations: [MobileBackupScheduler] uses WorkManager to
  /// persist that a backup is due; the app performs the backup when it next
  /// opens. [DesktopBackupScheduler] uses an in-process timer and also checks
}
