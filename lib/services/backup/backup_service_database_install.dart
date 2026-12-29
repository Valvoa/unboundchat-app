// SPDX-License-Identifier: MIT
part of 'backup_service.dart';

// Installation owns plaintext candidate lifetime, database rollback, and sync
// suspension until the paired asset/database commit is durably acknowledged.
extension _BackupDatabaseInstallation on BackupService {
  Future<bool> _restoreDatabase(
    _BackupOperationContext operation,
    BackupBlob databaseData, {
    required Future<void> Function(String fingerprint) onPreparedCandidate,
    required Future<void> Function() finalizeBeforeCommit,
    required Future<void> Function() beforeInstall,
    required bool Function() pairedCommitRecorded,
    required void Function() onCommittedInstall,
  }) async {
    final tempDir = await _createOperationTempDirectory(operation, 'install');
    final tempDbFile = File(p.join(tempDir.path, 'database.sqlite'));
    var replacementAttempted = false;
    var recoveredPreviousDatabase = false;
    var databaseInstalled = false;
    var installCompleted = false;
    var databaseReplacementStarted = false;
    var databaseCleanupComplete = false;
    Object? installError;
    Object? finalizationError;
    try {
      await databaseData.copyTo(
        tempDbFile,
        check: () => _requireCurrentOperation(operation),
      );
      _requireCurrentOperation(operation);
      // Partition replacement closes admission and drains sync before touching
      // the database. Consent is durable user intent, never a restore mutex.
      final db = operation.database;
      replacementAttempted = true;
      final replacement = runZoned(
        () => operation.partitionController.replaceActiveDatabase(
          onStage: (stage) {
            // Only controlled rebuild/recovery may adopt the durable journal.
            // The export lease handoff occurs earlier while install I/O is live.
            operation.restoreStageOwner!.controlledRecovery =
                stage ==
                    LocalDataDatabaseReplacementStage.rebuildingProviders ||
                stage ==
                    LocalDataDatabaseReplacementStage
                        .recoveringPreviousDatabase;
          },
          prepare: () async {
            _requireCurrentOperation(operation);
            // Admission and all native writers have drained. Before swapping
            // this destination database, settle its device-local byte debts;
            // portable archives deliberately carry no source-device stages.
            await (await WorkspaceStoragePaths.forIdentity(
              operation.identity,
            )).recoverPublicationStages(database: db);
            _requireCurrentOperation(operation);
          },
          install: () async {
            try {
              await beforeInstall();
              databaseReplacementStarted = true;
              databaseCleanupComplete = await db.closeAndReplace(
                tempDbFile,
                editPreparedCandidate: (candidateDatabase) async {
                  _requireCurrentOperation(operation);
                  await DriftHermesMessengerRepository(
                    candidateDatabase,
                  ).quarantineRestoredCandidate();
                  await RestoredChatsHold.begin(
                    candidateDatabase,
                    DateTime.now(),
                  );
                  _requireCurrentOperation(operation);
                },
                onPreparedCandidate: onPreparedCandidate,
              );
              if (!databaseCleanupComplete) {
                AppLogger.instance.event(
                  LogEvents.backupRestoreDatabaseDegraded,
                  fields: {'phase': LogValue.token('recovery_cleanup')},
                );
              }
              installCompleted = true;
              AppDatabase.restoreMayRevert = true;
            } catch (error) {
              installError = error;
              rethrow;
            }
          },
          canResumePreviousDatabase: (error) =>
              !databaseReplacementStarted ||
              (error is DatabaseRestoreException &&
                  error.canResumePreviousDatabase),
          finalizeBeforeCommit: () async {
            try {
              await finalizeBeforeCommit();
            } catch (error) {
              finalizationError = error;
              rethrow;
            }
          },
        ),
        zoneValues: {
          BackupService._restoreRecoveryZoneKey: operation.restoreStageOwner,
        },
      );
      // The replacement is durably queued before releasing the graph lease.
      // Its own partition transition waits for that lease, so holding it while
      // awaiting the replacement would deadlock.
      operation.releaseLease();
      final result = await replacement;
      recoveredPreviousDatabase = result.recoveredPreviousDatabase;
      databaseInstalled = installCompleted && !recoveredPreviousDatabase;
      if (!result.success) {
        if (pairedCommitRecorded()) {
          databaseInstalled = true;
          throw _PostInstallBackupException(
            'The media restore committed; forward cleanup or provider recovery remains pending',
            finalizationError ?? installError,
          );
        }

        if (installCompleted && recoveredPreviousDatabase) {
          final interrupted = finalizationError;
          if (interrupted is _BackupRestoreCrashInterruption) {
            throw interrupted;
          }
          throw _RestoreFinalizationBackupException(
            'Backup database finalization failed and the previous database '
            'was restored',
            finalizationError ?? installError,
          );
        }
        final error = installCompleted
            ? _PostInstallBackupException(
                'Backup database was installed but the local data partition '
                'remains blocked',
                installError,
              )
            : BackupException(
                recoveredPreviousDatabase
                    ? 'Backup database could not be installed'
                    : 'Backup database replacement was blocked',
                BackupErrorType.databaseError,
                installError,
              );
        _clearSyncKeyAfterRestore(operation);
        throw error;
      }
      databaseInstalled = true;

      // A restored database is detached from the old cloud identity, so the
      // old in-memory key must never survive. Preserve only the user's prior
      // enablement intent; the canonical unlock state will require a fresh
      // passphrase before any background sync can proceed.
      _clearSyncKeyAfterRestore(operation);
      // The paired journal and database have committed, and ordinary admission
      // is open. Native notification failures must never undo restored data.
      // Keep portable task intent/receipts for the existing startup and privacy
      // reconciliation retries. A timed-out attempt retains its own admission
      // until actual settlement; it cannot borrow restore maintenance authority.
      final reconcileReminders =
          operation.restoreStageOwner!.reconcileTaskReminders;
      if (reconcileReminders != null) {
        await boundedOr<void>(
          Future<void>.sync(reconcileReminders),
          fallback: null,
          within: const Duration(seconds: 10),
          onFailure: LogEvents.backupRestoreCleanupDegraded,
          fields: {'phase': LogValue.token('task_reminders')},
        );
      }

      // A failure removing the temporary copy can still occur in finally.
      onCommittedInstall();
      return databaseCleanupComplete;
    } on BackupException catch (error) {
      installError ??= error;
      rethrow;
    } catch (error, stackTrace) {
      installError ??= error;
      // The outer restore handler must recognize simulated crash interruptions
      // so it preserves the recovery journal instead of treating them as errors.
      if (error is _BackupRestoreCrashInterruption) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      throw BackupException(
        'Backup database could not be restored safely',
        BackupErrorType.databaseError,
        error,
      );
    } finally {
      if (!databaseInstalled &&
          replacementAttempted &&
          !recoveredPreviousDatabase) {
        _clearSyncKeyAfterRestore(operation);
      }
      if (await tempDir.exists()) {
        try {
          await _deleteTemporaryDirectory(tempDir);
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.backupRestoreCleanupDegraded,
            fields: {'phase': LogValue.token('restore_temporary_file')},
            error: error,
          );
          if (databaseInstalled) {
            throw _PostInstallBackupException(
              'Backup database was installed, but its temporary plaintext '
              'copy could not be removed securely',
              null,
            );
          }
          throw _RestorePlaintextCleanupException(installError ?? error);
        }
      }
    }
  }
}
