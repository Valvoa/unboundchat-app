// SPDX-License-Identifier: MIT
part of 'backup_service.dart';

extension _BackupRestorePayload on BackupService {
  void _throwIfRestoreCancelled(RestoreCancellationToken? cancellationToken) {
    if (cancellationToken?.isCancellationRequested ?? false) {
      throw const BackupException(
        'Backup restore cancelled',
        BackupErrorType.cancelled,
      );
    }
  }

  void _reportRestoreProgress({
    required RestoreCancellationToken? cancellationToken,
    required BackupProgressCallback? onProgress,
    required BackupProgress progress,
    bool pointOfNoReturn = false,
  }) {
    if (pointOfNoReturn) {
      if (!(cancellationToken?.markPointOfNoReturn() ?? true)) {
        _throwIfRestoreCancelled(cancellationToken);
      }
    } else {
      _throwIfRestoreCancelled(cancellationToken);
    }
    onProgress?.call(progress);
    if (!pointOfNoReturn) {
      _throwIfRestoreCancelled(cancellationToken);
    }
  }

  BackupProgressCallback? _restoreProgressCallback(
    RestoreCancellationToken? cancellationToken,
    BackupProgressCallback? onProgress,
  ) {
    if (cancellationToken == null && onProgress == null) return null;
    return (progress) => _reportRestoreProgress(
      cancellationToken: cancellationToken,
      onProgress: onProgress,
      progress: progress,
    );
  }

  /// Internal method to restore from backup data
  Future<RestoreResult> _restoreFromData({
    required _BackupOperationContext operation,
    required File data,
    String? securityKey,
    BackupProgressCallback? onProgress,
    RestoreCancellationToken? cancellationToken,
    RestorePartialConfirmation? confirmPartialRestore,
  }) async {
    if (BackupService._restoreRecoveryRuns.containsKey(operation.identity)) {
      throw const BackupException(
        'Restore recovery is still in progress',
        BackupErrorType.fileAccessDenied,
      );
    }
    if (BackupService._liveRestoreStageOwners.containsKey(operation.identity)) {
      throw const BackupException(
        'A restore already owns this partition',
        BackupErrorType.fileAccessDenied,
      );
    }
    operation.restoreStageOwner = _RestoreStageOwner();
    BackupService._liveRestoreStageOwners[operation.identity] =
        operation.restoreStageOwner!;
    try {
      return await _restoreFromDataOwned(
        operation: operation,
        data: data,
        confirmPartialRestore: confirmPartialRestore,
        securityKey: securityKey,
        onProgress: onProgress,
        cancellationToken: cancellationToken,
      );
    } finally {
      operation.releaseRestoreStageOwnership();
    }
  }

  Future<RestoreResult> _restoreFromDataOwned({
    required _BackupOperationContext operation,
    required File data,
    String? securityKey,
    BackupProgressCallback? onProgress,
    RestoreCancellationToken? cancellationToken,
    RestorePartialConfirmation? confirmPartialRestore,
  }) async {
    final totalStopwatch = Stopwatch()..start();
    final operationId = identityHashCode(operation);
    final stageStopwatch = Stopwatch();
    final restoreProgress = _restoreProgressCallback(
      cancellationToken,
      onProgress,
    );

    _PreparedRestore? unjournaledSources;
    Directory? decodedDirectory;
    try {
      _throwIfRestoreCancelled(cancellationToken);
      if (await _secureStorage.readPendingBackupRestoreTransaction() != null) {
        throw const BackupException(
          'Pending restore recovery must finish before another restore',
          BackupErrorType.fileAccessDenied,
        );
      }
      RestoreGuard.restoring.add(operation.identity);
      _requireCurrentOperation(operation);
      final inputStat = await data.stat();
      final headerFile = await data.open();
      late Uint8List header;
      try {
        header = await headerFile.read(BackupFileHeader.headerSize);
      } finally {
        await headerFile.close();
      }
      final fileVersion = _encryptionService.getBackupFileVersion(header);
      final isEncrypted = _encryptionService.isBackupEncrypted(header);
      final isV2Encrypted =
          fileVersion == BackupFileHeader.versionWrappedEncrypted ||
          fileVersion == BackupFileHeader.versionChunkedEncrypted;

      AppLogger.instance.event(
        LogEvents.backupRestoreProgress,
        fields: {
          'phase': LogValue.token('started'),
          'operationId': LogValue.count(operationId),
          'encrypted': LogValue.flag(isEncrypted),
          'byteCount': LogValue.count(await data.length()),
        },
      );

      final hasPassphrase = securityKey != null && securityKey.isNotEmpty;
      final localKeyMaterial = isV2Encrypted && !hasPassphrase
          ? await _secureStorage.getBackupEncryptionKeyMaterial()
          : null;
      late DiskBackup extracted;
      late _PreparedRestore preparedRestore;
      Map<String, String>? apiKeysToRestore;
      BackupLegacyAttachmentPlan? legacyAttachments;
      if (isEncrypted) {
        restoreProgress?.call(
          const BackupProgress(stage: BackupStage.decrypting, progress: 0.0),
        );
      }
      decodedDirectory = await _createOperationTempDirectory(
        operation,
        'decode',
      );
      void check() {
        _requireCurrentOperation(operation);
        _throwIfRestoreCancelled(cancellationToken);
      }

      await BackupStorageCapacity.require(
        decodedDirectory,
        2 * await data.length(),
      );
      await _encryptionService.consumeBackupFileScoped<void>(
        file: data,
        archive: File(p.join(decodedDirectory.path, 'archive.zip')),
        check: check,
        securityKey: securityKey,
        keyMaterial: localKeyMaterial,
        consume: (archiveData, mediaKeys) async {
          if (isEncrypted) {
            restoreProgress?.call(
              const BackupProgress(
                stage: BackupStage.decrypting,
                progress: 1.0,
              ),
            );
          }
          _requireCurrentOperation(operation);
          stageStopwatch.reset();
          stageStopwatch.start();
          extracted = await _fileService.extractArchiveFile(
            archiveData,
            Directory(p.join(decodedDirectory!.path, 'entries')),
            check: check,
            onProgress: restoreProgress,
          );
          await archiveData.delete();
          _requireCurrentOperation(operation);
          stageStopwatch.stop();
          AppLogger.instance.event(
            LogEvents.backupRestoreProgress,
            fields: {
              'phase': LogValue.token('archive_extracted'),
              'schemaVersion': LogValue.number(
                extracted.manifest.schemaVersion,
              ),
              'attachmentCount': LogValue.count(extracted.attachments.length),
              'elapsedMs': LogValue.elapsed(stageStopwatch.elapsed),
            },
          );

          // Disk extraction verifies CRCs and checksums for present entries.
          stageStopwatch.reset();
          stageStopwatch.start();
          _requireCurrentOperation(operation);
          stageStopwatch.stop();
          AppLogger.instance.event(
            LogEvents.backupRestoreProgress,
            fields: {
              'phase': LogValue.token('checksums_verified'),
              'count': LogValue.count(extracted.manifest.checksums.length),
              'elapsedMs': LogValue.elapsed(stageStopwatch.elapsed),
            },
          );

          // Version 1 archives had no inclusion marker and deliberately retain
          // their historical replace-all settings semantics.
          if (extracted.manifest.settingsIncluded) {
            _validatePreferences(extracted.preferences);
          }
          if (extracted.encryptedApiKeys != null &&
              extracted.encryptedApiKeys!.isNotEmpty &&
              (isV2Encrypted ||
                  (securityKey != null && securityKey.isNotEmpty))) {
            apiKeysToRestore = isV2Encrypted
                ? _decodePlainApiKeys(extracted.encryptedApiKeys!)
                : await _decryptApiKeys(
                    extracted.encryptedApiKeys!,
                    securityKey!,
                  );
            _requireCurrentOperation(operation);
            try {
              _secureStorage.validateApiKeyImport(apiKeysToRestore!);
            } on SecureStorageException {
              throw const BackupException(
                'Backup contains unsupported API key data',
                BackupErrorType.corruptedBackup,
              );
            }
          }

          if (extracted.manifest.version case 1 || 2 || 3 || 4) {
            legacyAttachments = await preflightRestoreAttachments(
              backup: extracted,
              data: data,
              inputStat: inputStat,
              ref: _ref,
              identity: operation.identity,
              database: operation.database,
              releaseLease: operation.releaseLease,
              resumeLease: operation.resumeLease,
              confirm: confirmPartialRestore,
              cancellationToken: cancellationToken,
              check: check,
              operationId: operationId,
              totalStopwatch: totalStopwatch,
            );
          }
          preparedRestore = await _prepareRestorePayload(
            operation: operation,
            backup: extracted,
            legacyAttachments: legacyAttachments?.blobs,
            mediaKeys: mediaKeys,
            check: check,
          );
          unjournaledSources = preparedRestore;
          _requireCurrentOperation(operation);
          _throwIfRestoreCancelled(cancellationToken);
        },
      );

      late _BackupRestoreTransaction transaction;
      try {
        transaction = await _createRestoreTransaction(
          operation: operation,
          prepared: preparedRestore,
          preferencesIncluded: extracted.manifest.settingsIncluded,
          preferences: extracted.preferences,
          apiKeys: apiKeysToRestore,
        );
        unjournaledSources = null;
      } on _BackupRestoreCrashInterruption {
        // The journal now owns recovery after the simulated interruption.
        unjournaledSources = null;
        rethrow;
      }
      var installCommitted = false;
      var savingReporting = false;
      try {
        _throwIfRestoreCancelled(cancellationToken);
        await _activateRestoreAssets(transaction.assets);
        _requireCurrentOperation(operation);
        _throwIfRestoreCancelled(cancellationToken);
        transaction = await _advanceRestoreTransaction(
          transaction,
          _BackupRestorePhase.assetsActivated,
          BackupRestoreCrashPoint.assetsActivated,
        );
        await _cleanupRestoreAssetSources(transaction.assets);
        _throwIfRestoreCancelled(cancellationToken);

        if (transaction.preferencesIncluded) {
          restoreProgress?.call(
            const BackupProgress(
              stage: BackupStage.restoringPreferences,
              progress: 0.0,
            ),
          );
          stageStopwatch.reset();
          stageStopwatch.start();
          await _restorePreferenceValues(
            await _restorePreferenceStore(),
            {...transaction.newPreferences}..remove(BackupReportingChoice.key),
          );
          _requireCurrentOperation(operation);
          _throwIfRestoreCancelled(cancellationToken);
          stageStopwatch.stop();
          AppLogger.instance.event(
            LogEvents.backupRestoreProgress,
            fields: {
              'phase': LogValue.token('preferences_restored'),
              'count': LogValue.count(extracted.preferences.length),
              'elapsedMs': LogValue.elapsed(stageStopwatch.elapsed),
            },
          );
          restoreProgress?.call(
            const BackupProgress(
              stage: BackupStage.restoringPreferences,
              progress: 1.0,
            ),
          );
        }
        transaction = await _advanceRestoreTransaction(
          transaction,
          _BackupRestorePhase.preferencesApplied,
          BackupRestoreCrashPoint.preferencesApplied,
        );
        _throwIfRestoreCancelled(cancellationToken);

        if (transaction.apiKeysIncluded) {
          restoreProgress?.call(
            const BackupProgress(
              stage: BackupStage.restoringApiKeys,
              progress: 0.0,
            ),
          );
          _requireCurrentOperation(operation);
          _throwIfRestoreCancelled(cancellationToken);
          await _secureStorage.importAllApiKeys(transaction.newApiKeys);
          _requireCurrentOperation(operation);
          _throwIfRestoreCancelled(cancellationToken);
          restoreProgress?.call(
            const BackupProgress(
              stage: BackupStage.restoringApiKeys,
              progress: 1.0,
            ),
          );
        }
        transaction = await _advanceRestoreTransaction(
          transaction,
          _BackupRestorePhase.apiKeysApplied,
          BackupRestoreCrashPoint.apiKeysApplied,
        );
        _throwIfRestoreCancelled(cancellationToken);

        _reportRestoreProgress(
          cancellationToken: cancellationToken,
          onProgress: onProgress,
          pointOfNoReturn: true,
          progress: const BackupProgress(
            stage: BackupStage.restoringDatabase,
            progress: 0.0,
            cancellable: false,
          ),
        );
        if (transaction.preferencesIncluded) {
          savingReporting = true;
          await _saveRestoredReporting(
            extracted.preferences[BackupReportingChoice.key],
            transaction.oldPreferences[BackupReportingChoice.key],
          );
          savingReporting = false;
        }
        stageStopwatch.reset();
        stageStopwatch.start();
        final cleanupComplete = await _restoreDatabase(
          operation,
          preparedRestore.databaseData,
          onPreparedCandidate: (fingerprint) async {
            _requireCurrentOperation(operation);
            transaction = transaction.withCandidateFingerprint(fingerprint);
            await _secureStorage.writePendingBackupRestoreTransaction(
              transaction.encode(),
            );
            _requireCurrentOperation(operation);
          },
          beforeInstall: () async {
            final media = transaction.media;
            if (media != null) {
              await HermesMediaVault.activateRestoreSet(
                operation.identity,
                media,
                transaction.mediaPhase!,
                (phase) async {
                  transaction = await _persistMediaPhase(transaction, phase);
                  _mediaCrashPoint(phase);
                },
              );
            }
          },
          onCommittedInstall: () => installCommitted = true,
          pairedCommitRecorded: () =>
              transaction.phase == _BackupRestorePhase.committed ||
              transaction.mediaPhase == HermesMediaRestorePhase.committed,
          finalizeBeforeCommit: () async {
            await _verifyActiveRestoreAssets(transaction.assets);
            transaction = await _advanceRestoreTransaction(
              transaction,
              _BackupRestorePhase.databaseInstalled,
              BackupRestoreCrashPoint.databaseInstalled,
            );
            if (transaction.media != null) {
              await _verifyInstalledMediaPair(transaction);
              await AppDatabase.beginInProcessRestoreCommit();
              transaction = await _persistMediaPhase(
                transaction,
                HermesMediaRestorePhase.committed,
              );
              _mediaCrashPoint(HermesMediaRestorePhase.committed);
              if (!await AppDatabase.finalizeInProcessInstalledRestores()) {
                throw StateError('Committed database cleanup is incomplete');
              }
              await HermesMediaVault.finishRestoreSet(
                operation.identity,
                transaction.media!,
              );
              // Journal ownership also covers the install candidate until its
              // finally finishes. The successful outer await clears the record.
            }
            // The controller keeps admission closed until this receipt and
            // lower database finalization settle. Failed journal deletion must
            // never make later normal writes look like an uninstalled restore.
            await AppDatabase.beginInProcessRestoreCommit();
            final committed = transaction.withPhase(
              _BackupRestorePhase.committed,
            );
            await _saveReceipt(committed);
            transaction = committed;
            AppLogger.instance.event(
              LogEvents.backupRestoreProgress,
              fields: {'phase': LogValue.token('committed')},
            );
          },
        );
        stageStopwatch.stop();
        AppLogger.instance.event(
          LogEvents.backupRestoreProgress,
          fields: {
            'phase': LogValue.token('database_restored'),
            'byteCount': LogValue.count(preparedRestore.databaseData.length),
            'elapsedMs': LogValue.elapsed(stageStopwatch.elapsed),
          },
        );
        if (cleanupComplete) {
          try {
            await _secureStorage.deletePendingBackupRestoreTransaction();
          } catch (error) {
            AppLogger.instance.event(
              LogEvents.backupRestoreCleanupDegraded,
              fields: {'phase': LogValue.token('recovery_journal')},
              error: error,
            );
          }
        }
        restoreProgress?.call(
          const BackupProgress(
            stage: BackupStage.restoringDatabase,
            progress: 1.0,
            cancellable: false,
          ),
        );
      } catch (error, stackTrace) {
        if (error is _PostInstallBackupException &&
            installCommitted &&
            legacyAttachments?.preview != null) {
          // The installer has logged the deletion fault. Leave the committed
          // journal for forward cleanup and report the installed partial result.
          if (transaction.preferencesIncluded) {
            await _settleRestoredReportingGuard(
              extracted.preferences[BackupReportingChoice.key],
            );
          }
          return _completeRestore(
            extracted,
            legacyAttachments,
            restoreProgress,
            totalStopwatch,
            operationId,
            postInstallError: error,
          );
        }
        if (error is _PostInstallBackupException ||
            error is _BackupRestoreCrashInterruption) {
          Error.throwWithStackTrace(error, stackTrace);
        }
        final preserveRecoveryState =
            error is _RestoreFinalizationBackupException ||
            error is _RestorePlaintextCleanupException;
        try {
          await _applyRestoreTransactionOutcome(
            transaction,
            rollForward: false,
          );
          if (!preserveRecoveryState) {
            await _secureStorage.deletePendingBackupRestoreTransaction();
          }
        } catch (rollbackError) {
          AppLogger.instance.event(
            LogEvents.backupRestoreRollbackFailed,
            error: rollbackError,
          );
          // The person sees why the answer was not saved; the kept journal
          // retries the rollback.
          if (savingReporting) Error.throwWithStackTrace(error, stackTrace);
          throw BackupException(
            error is BackupException
                ? '${error.message}; rollback recovery must retry'
                : 'Backup restore rollback could not be completed safely',
            BackupErrorType.fileAccessDenied,
            error,
          );
        }
        Error.throwWithStackTrace(error, stackTrace);
      }

      // Past the rollback above, nothing can return the settings snapshot, so
      // the guard of an earlier unacknowledged yes can no longer come back.
      if (transaction.preferencesIncluded) {
        await _settleRestoredReportingGuard(
          extracted.preferences[BackupReportingChoice.key],
        );
      }
      return _completeRestore(
        extracted,
        legacyAttachments,
        restoreProgress,
        totalStopwatch,
        operationId,
      );
    } catch (e, stackTrace) {
      if (unjournaledSources case final prepared?) {
        if (prepared.media case final media?) {
          await _discardAbandonedRestoreMedia(
            operation.identity,
            media.operationToken,
          );
        }
        await _deleteRestoreDirectories(
          prepared.assets.map((asset) => asset.stage),
          preserveOriginalFailure: true,
        );
        try {
          await _cleanupRestoreAssetSources(prepared.assets);
        } catch (cleanupError) {
          AppLogger.instance.event(
            LogEvents.backupRestoreCleanupDegraded,
            fields: {'phase': LogValue.token('unjournaled_sources')},
            error: cleanupError,
          );
        }
      }
      totalStopwatch.stop();
      AppLogger.instance.event(
        e is BackupException && e.type == BackupErrorType.cancelled
            ? LogEvents.backupRestoreCancelled
            : LogEvents.backupRestoreFailed,
        fields: {
          'phase': LogValue.token('apply'),
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(totalStopwatch.elapsed),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      onProgress?.call(
        BackupProgress(
          stage: BackupStage.failed,
          progress: 0.0,
          cancellable: cancellationToken?.isCancellable ?? true,
        ),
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
      if (decodedDirectory != null) {
        await BackupBlob.cleanupDirectory(
          decodedDirectory,
          reason: BackupCleanupReason.decodedPayload,
          delete: _deleteTemporaryDirectory,
        );
      }
    }
  }

  RestoreResult _completeRestore(
    DiskBackup extracted,
    BackupLegacyAttachmentPlan? legacyAttachments,
    BackupProgressCallback? restoreProgress,
    Stopwatch totalStopwatch,
    int operationId, {
    _PostInstallBackupException? postInstallError,
  }) {
    final attachmentCount =
        legacyAttachments?.blobs.length ?? extracted.attachments.length;
    final fileCount =
        attachmentCount +
        extracted.projectVaultFiles.length +
        extracted.agentFiles.length;
    if (fileCount != 0) {
      restoreProgress?.call(
        const BackupProgress(
          stage: BackupStage.restoringAttachments,
          progress: 1.0,
          cancellable: false,
        ),
      );
      AppLogger.instance.event(
        LogEvents.backupRestoreProgress,
        fields: {
          'phase': LogValue.token('files_restored'),
          'operationId': LogValue.count(operationId),
          'count': LogValue.count(fileCount),
        },
      );
    }

    restoreProgress?.call(
      const BackupProgress(
        stage: BackupStage.complete,
        progress: 1.0,
        cancellable: false,
      ),
    );

    totalStopwatch.stop();
    final partial = legacyAttachments?.preview?.summary;
    final stats = extracted.manifest.statistics;
    AppLogger.instance.event(
      LogEvents.backupRestoreOk,
      error: postInstallError,
      fields: {
        'operationId': LogValue.count(operationId),
        'conversationCount': LogValue.count(stats.conversationsCount),
        'messageCount': LogValue.count(stats.messagesCount),
        'attachmentCount': LogValue.count(
          partial?.restoredAttachmentCount ?? stats.attachmentsCount,
        ),
        if (partial != null) ...{
          'restoredAttachmentCount': LogValue.count(
            partial.restoredAttachmentCount,
          ),
          'omittedSharedBasenameCount': LogValue.count(
            partial.omittedSharedBasenameCount,
          ),
          'omittedMissingPayloadCount': LogValue.count(
            partial.omittedMissingPayloadCount,
          ),
        },
        'elapsedMs': LogValue.elapsed(totalStopwatch.elapsed),
      },
    );

    return partial == null
        ? RestoreResult.success(stats: stats)
        : RestoreResult.partial(
            stats: stats.withAttachmentInventory(
              count: partial.restoredAttachmentCount,
              sizeBytes: legacyAttachments!.blobs.values.fold(
                0,
                (total, blob) => total + blob.length,
              ),
            ),
            summary: partial,
            postInstallErrorType: postInstallError?.type,
          );
  }

  Future<void> _discardAbandonedRestoreMedia(
    LocalDataIdentity identity,
    String mediaToken,
  ) async {
    try {
      await HermesMediaVault.discardPreparedRestore(identity, mediaToken);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.backupRestoreCleanupDegraded,
        fields: {'phase': LogValue.token('prepared_media')},
        error: error,
      );
    }
  }

  Future<void> _prepareCandidateMedia(
    AppDatabase candidate,
    _BackupOperationContext operation,
    String token,
    List<HermesMediaBackupEntry> promises,
    Map<String, BackupBlob> files,
    BackupDataKeyScope? keys,
    void Function() check,
    void Function() onStageAttempt,
  ) async {
    if (!await candidate.tableExists('hermes_media_assets')) {
      if (promises.isNotEmpty || files.isNotEmpty) {
        throw const FormatException('Backup media schema is missing');
      }
      return;
    }
    final ready = await candidate
        .customSelect(
          "SELECT asset_id,generation FROM hermes_media_assets WHERE state='ready' ORDER BY asset_id",
        )
        .get();
    if (ready.length != promises.length ||
        files.length != promises.length ||
        promises.isNotEmpty &&
            (keys == null || !operation.identity.isAuthenticated)) {
      throw const FormatException(
        'Backup media promises do not match the candidate',
      );
    }
    final repository = DriftHermesMessengerRepository(candidate);
    for (var index = 0; index < promises.length; index++) {
      _requireCurrentOperation(operation);
      final promise = promises[index];
      promise.validate();
      if (ready[index].read<String>('asset_id') != promise.assetId ||
          ready[index].read<int>('generation') != promise.generation) {
        throw const FormatException('Backup media generation mismatch');
      }
      final reachable = await candidate
          .customSelect(
            'SELECT 1 FROM hermes_message_media WHERE asset_id=? AND asset_generation=? LIMIT 1',
            variables: [
              Variable(promise.assetId),
              Variable(promise.generation),
            ],
          )
          .get();
      if (reachable.isEmpty) {
        throw const FormatException('Backup media is not reachable');
      }
      final bytes = files['${promise.assetId}.uhb'];
      if (bytes == null ||
          bytes.length != promise.encryptedSize ||
          bytes.digest != promise.encryptedSha256) {
        throw const FormatException('Backup media ciphertext promise failed');
      }
      final asset = (await repository.readMediaAsset(
        HermesMediaAssetVersion(promise.assetId, promise.generation),
      ))!;
      await candidate.customStatement(
        "UPDATE hermes_media_assets SET state='staging',local_ciphertext_size=NULL,"
        'local_ciphertext_sha256=NULL,envelope_version=NULL,key_version=NULL WHERE asset_id=? AND generation=?',
        [promise.assetId, promise.generation],
      );
      final vault = _ref.read(hermesMediaVaultProvider);
      if (vault == null) {
        throw StateError('Restored media requires an authenticated vault');
      }
      late HermesStoredMedia local;
      await const BackupMediaStreamCodec().decodeInto(
        keys: keys!,
        asset: asset,
        ciphertext: bytes,
        check: check,
        consume: (plaintext) async {
          onStageAttempt();
          local = await vault.stageRestoredFile(
            operationToken: token,
            asset: asset,
            plaintext: plaintext,
          );
        },
      );
      _requireCurrentOperation(operation);
      await candidate.customStatement(
        "UPDATE hermes_media_assets SET state='ready',local_name=?,"
        'local_ciphertext_size=?,local_ciphertext_sha256=?,envelope_version=1,key_version=1,reason_code=NULL '
        "WHERE asset_id=? AND generation=? AND state='staging'",
        [
          '${promise.assetId}.uhm',
          local.ciphertextSize,
          local.ciphertextSha256,
          promise.assetId,
          promise.generation,
        ],
      );
    }
  }

  Future<_PreparedRestore> _prepareRestorePayload({
    required _BackupOperationContext operation,
    required DiskBackup backup,
    required Map<int, BackupBlob>? legacyAttachments,
    required BackupDataKeyScope? mediaKeys,
    required void Function() check,
  }) async {
    final databaseData = backup.databaseData;
    final attachments = backup.attachments;
    final projectVaultFiles = backup.projectVaultFiles;
    final agentFiles = backup.agentFiles;
    final workspaceFiles = backup.workspaceFiles;
    final manifest = backup.manifest;
    final mediaFiles = backup.hermesMedia;
    final attachmentRoot = await AppDirectories.getAttachmentsDirectory(
      identity: operation.identity,
    );
    check();
    final projectRoot = await AppDirectories.getProjectVaultsDirectory(
      identity: operation.identity,
    );
    check();
    final agentRoot = await AppDirectories.getAgentWorkspacesDirectory(
      identity: operation.identity,
    );
    check();
    final workspaceStorage = await WorkspaceStoragePaths.forIdentity(
      operation.identity,
    );
    final tempDir = await _createOperationTempDirectory(operation, 'preflight');
    final token = p.basename(tempDir.path);
    final mediaToken = const Uuid().v4();
    HermesMediaRestoreSet? mediaSet;
    var mediaStageAttempted = false;

    final candidate = File(p.join(tempDir.path, 'database.sqlite'));
    final attachmentStage = Directory(
      p.join(attachmentRoot.path, '.restore-stage-$token'),
    );
    final projectStage = Directory(
      p.join(projectRoot.path, '.restore-stage-$token'),
    );
    final agentStage = Directory(
      p.join(agentRoot.path, '.restore-stage-$token'),
    );
    final attachmentFinal = Directory(
      p.join(attachmentRoot.path, 'restored', token),
    );
    final projectFinal = Directory(p.join(projectRoot.path, 'restored', token));
    final agentFinal = Directory(p.join(agentRoot.path, 'restored', token));
    final workspaceStage = Directory(
      p.join(workspaceStorage.root.path, '.restore-stage-$token'),
    );
    final workspaceFinal = Directory(
      p.join(workspaceStorage.root.path, 'restored', token),
    );
    List<_RestoreAsset> workspaceAssets = const [];
    final attachmentSource = Directory(p.join(tempDir.path, 'attachments'));
    final projectSource = Directory(p.join(tempDir.path, 'project_vaults'));
    final agentSource = Directory(p.join(tempDir.path, 'agent_workspaces'));
    final workspaceSource = Directory(p.join(tempDir.path, 'workspace_v2'));
    var retainedSources = false;
    final attachmentPromises = <String, BackupWorkspaceEntry>{};
    final projectPromises = <String, BackupWorkspaceEntry>{};
    final agentPromises = <String, BackupWorkspaceEntry>{};

    try {
      await databaseData.copyTo(candidate, check: check);
      check();
      // The manifest does not record the database schema, so a backup from a
      // newer app is only recognisable here, before the snapshot is edited.
      final candidateVersion = await AppDatabase.inspectFileReadOnly(
        candidate,
        (snapshot) async =>
            (await snapshot.customSelect('PRAGMA user_version').getSingle())
                .read<int>('user_version'),
      );
      if (candidateVersion > AppDatabase.currentSchemaVersion) {
        throw const BackupException(
          'The backup database schema is newer than this app supports',
          BackupErrorType.incompatibleVersion,
        );
      }
      check();
      await AppDatabase.editBackupSnapshot(candidate, (restoreDb) async {
        await restoreDb.transaction(() async {
          final attachmentRows = await readRestoreAttachmentRows(restoreDb);
          await stripDeviceLocalMessageAuthority(
            restoreDb,
            requireCurrent: () => _requireCurrentOperation(operation),
          );
          workspaceAssets = await _prepareWorkspaceFiles(
            database: restoreDb,
            operation: operation,
            version: manifest.version,
            entries: manifest.workspaceFiles,
            blobs: workspaceFiles,
            projectFiles: projectVaultFiles,
            agentFiles: agentFiles,
            stage: workspaceStage,
            active: workspaceFinal,
            storage: workspaceStorage,
            source: workspaceSource,
            check: check,
          );
          for (final row in attachmentRows) {
            final id = row.read<int>('id');
            final fileName = AttachmentStoragePath.safeFileName(
              row.read<String>('file_name'),
              attachmentId: 'attachment-$id',
            );
            final relativePath = p.relative(
              AttachmentStoragePath.withinDirectory(
                attachmentSource.path,
                p.join('by-id', '$id', fileName),
              ),
              from: attachmentSource.path,
            );
            final bytes = legacyAttachments == null
                ? restoreAttachmentArchiveData(attachments, row)
                : legacyAttachments[id];
            if (bytes == null) {
              await restoreDb.customStatement(
                'DELETE FROM attachments WHERE id = ?',
                [id],
              );
              continue;
            }
            await _writePromisedSource(
              attachmentSource,
              relativePath,
              bytes,
              attachmentPromises,
              check,
            );
            check();
            await restoreDb.customStatement(
              'UPDATE attachments '
              'SET file_path = ?, thumbnail_path = NULL WHERE id = ?',
              [
                AttachmentStoragePath.withinDirectory(
                  attachmentFinal.path,
                  relativePath,
                ),
                id,
              ],
            );
          }

          final projectRows = await restoreDb.tableExists('project_files')
              ? await restoreDb
                    .customSelect(
                      'SELECT id, file_path, file_name '
                      'FROM project_files ORDER BY id',
                    )
                    .get()
              : <QueryRow>[];
          for (final row in projectRows) {
            final id = row.read<int>('id');
            final oldPath = row.read<String>('file_path');
            final relativePath = p.join(
              'files',
              '$id',
              _safeOwnedFileName(
                row.read<String>('file_name'),
                oldPath,
                stableFallback: 'project-file-$id',
              ),
            );
            final bytes = _projectArchiveData(projectVaultFiles, oldPath);
            if (bytes != null) {
              await _writePromisedSource(
                projectSource,
                relativePath,
                bytes,
                projectPromises,
                check,
              );
              check();
            }
            await restoreDb.customStatement(
              'UPDATE project_files SET file_path = ? WHERE id = ?',
              [p.join(projectFinal.path, relativePath), id],
            );
          }

          final revisionRows =
              await restoreDb.tableExists('project_file_revisions')
              ? await restoreDb
                    .customSelect(
                      'SELECT id, project_file_id, revision_number, file_path '
                      'FROM project_file_revisions ORDER BY id',
                    )
                    .get()
              : <QueryRow>[];
          for (final row in revisionRows) {
            final id = row.read<int>('id');
            final oldPath = row.read<String>('file_path');
            final relativePath = p.join(
              'revisions',
              '${row.read<int>('project_file_id')}',
              '${row.read<int>('revision_number')}',
              _safeOwnedFileName(
                '',
                oldPath,
                stableFallback: 'project-revision-$id',
              ),
            );
            final bytes = _projectArchiveData(projectVaultFiles, oldPath);
            if (bytes != null) {
              await _writePromisedSource(
                projectSource,
                relativePath,
                bytes,
                projectPromises,
                check,
              );
              check();
            }
            await restoreDb.customStatement(
              'UPDATE project_file_revisions SET file_path = ? WHERE id = ?',
              [p.join(projectFinal.path, relativePath), id],
            );
          }
          if (manifest.version >= 4) {
            final expected = <String>{};
            for (final table in const [
              'agent_workspace_files',
              'agent_artifact_revisions',
            ]) {
              final kind = table == 'agent_workspace_files'
                  ? 'workspace'
                  : 'revision';
              final rows = await restoreDb
                  .customSelect('SELECT id, file_path FROM $table ORDER BY id')
                  .get();
              for (final row in rows) {
                final id = row.read<int>('id');
                final key = '$kind-$id';
                expected.add(key);
                final bytes = agentFiles[key];
                if (bytes == null) {
                  throw const BackupException(
                    'Agent file is missing from backup',
                    BackupErrorType.checksumMismatch,
                  );
                }
                final relativePath = p.join(
                  kind,
                  '$id',
                  _safeOwnedFileName(
                    '',
                    row.read<String>('file_path'),
                    stableFallback: '$kind-$id',
                  ),
                );
                await _writePromisedSource(
                  agentSource,
                  relativePath,
                  bytes,
                  agentPromises,
                  check,
                );
                check();
                await restoreDb.customStatement(
                  'UPDATE $table SET file_path = ? WHERE id = ?',
                  [p.join(agentFinal.path, relativePath), id],
                );
              }
            }
            if (expected.length != agentFiles.length ||
                !expected.containsAll(agentFiles.keys)) {
              throw const BackupException(
                'Agent file links do not match backup',
                BackupErrorType.checksumMismatch,
              );
            }
          }
          await _scrubCloudIdentityMetadata(restoreDb);
        });
        await _prepareCandidateMedia(
          restoreDb,
          operation,
          mediaToken,
          manifest.hermesMedia,
          mediaFiles,
          mediaKeys,
          check,
          () => mediaStageAttempted = true,
        );
      });
      check();
      await AppDatabase.validateRestoreCandidate(candidate);
      check();
      if (operation.identity.isAuthenticated) {
        mediaStageAttempted = true;
        mediaSet = await HermesMediaVault.captureRestoreSet(
          operation.identity,
          mediaToken,
          {
            for (final entry in manifest.hermesMedia)
              entry.assetId: entry.generation,
          },
        );
      }
      final candidateBytes = await BackupBlob.capture(
        candidate,
        File(
          p.join(
            databaseData.file.parent.parent.path,
            'prepared-database.sqlite',
          ),
        ),
        check: check,
      );
      await candidate.delete();
      retainedSources = true;
      return _PreparedRestore(
        media: mediaSet,
        databaseData: candidateBytes,
        assets: [
          _RestoreAsset(
            stage: attachmentStage,
            active: attachmentFinal,
            sourceStage: attachmentSource,
            files: attachmentPromises,
          ),
          _RestoreAsset(
            stage: projectStage,
            active: projectFinal,
            sourceStage: projectSource,
            files: projectPromises,
          ),
          _RestoreAsset(
            stage: agentStage,
            active: agentFinal,
            sourceStage: agentSource,
            files: agentPromises,
          ),
          ...workspaceAssets,
        ],
      );
    } catch (error, stackTrace) {
      if (mediaStageAttempted) {
        await _discardAbandonedRestoreMedia(operation.identity, mediaToken);
      }
      await _deleteRestoreDirectories([
        attachmentStage,
        projectStage,
        agentStage,
        workspaceStage,
        for (final asset in workspaceAssets) asset.stage,
      ], preserveOriginalFailure: true);
      // The apply boundary reports the original classification.
      if (error is BackupException) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      final failure = switch (error) {
        DatabaseRestoreException() => BackupException(
          error.message,
          BackupErrorType.databaseError,
          error,
        ),
        FileSystemException() => BackupException(
          'Backup files could not be staged safely',
          BackupErrorType.fileAccessDenied,
          error,
        ),
        _ => BackupException(
          'Backup restore data could not be prepared safely',
          BackupErrorType.corruptedBackup,
          error,
        ),
      };
      Error.throwWithStackTrace(failure, stackTrace);
    } finally {
      if (!retainedSources) {
        try {
          if (await tempDir.exists()) await _deleteTemporaryDirectory(tempDir);
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.backupRestoreCleanupDegraded,
            fields: {'phase': LogValue.token('candidate_temporary_file')},
            error: error,
          );
        }
      }
    }
  }

  Future<void> _scrubCloudIdentityMetadata(AppDatabase database) async {
    // These rows are tied to the account/cloud session that produced the
    // archive and cannot be inherited by the restoring partition.
    for (final table in const [
      'conversation_preferences',
      'runtime_v2_sync_aliases',
      'runtime_v2_file_cleanup_intents',
      'workspace_publication_stages',
      'sync_generation_reconciliations',
      'sync_queue',
      'sync_state',
      'connector_sync_cursors',
      'connector_items',
      'connector_accounts',
      'subscription_cache',
    ]) {
      if (await database.tableExists(table)) {
        await database.customStatement('DELETE FROM $table');
      }
    }

    final tables = await database
        .customSelect(
          "SELECT name FROM sqlite_master "
          "WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
        )
        .get();
    for (final tableRow in tables) {
      final table = tableRow.read<String>('name');
      final escapedTable = table.replaceAll('"', '""');
      final columnRows = await database
          .customSelect('PRAGMA table_info("$escapedTable")')
          .get();
      final assignments = <String>[];
      for (final columnRow in columnRows) {
        final column = columnRow.read<String>('name');
        final escapedColumn = column.replaceAll('"', '""');
        if (column == 'sync_id' || column.endsWith('_sync_id')) {
          assignments.add('"$escapedColumn" = NULL');
        } else if (column == 'synced_at') {
          assignments.add('"$escapedColumn" = NULL');
        } else if (column == 'local_revision' ||
            column == 'remote_revision' ||
            column == 'server_revision') {
          assignments.add('"$escapedColumn" = 0');
        } else if (column == 'reminder_notification_id') {
          assignments.add('"$escapedColumn" = NULL');
        } else if (column == 'sync_disposition') {
          assignments.add(
            '"$escapedColumn" = CASE WHEN "$escapedColumn" IN (\'localOnly\',\'repairRequired\') THEN "$escapedColumn" ELSE \'detached\' END',
          );
        } else if (column == 'pending_sync') {
          assignments.add('"$escapedColumn" = 0');
        }
      }
      if (assignments.isNotEmpty) {
        await database.customStatement(
          'UPDATE "$escapedTable" SET ${assignments.join(', ')}',
        );
      }
    }
  }

  Future<void> _writeStagedFile(
    Directory stageRoot,
    String relativePath,
    BackupBlob bytes,
    void Function() check,
  ) async {
    final target = File(p.join(stageRoot.path, relativePath));
    if (!p.isWithin(stageRoot.path, target.path)) {
      throw const FormatException('Staged file escaped restore directory');
    }
    await _requireUnlinkedRestoreSource(target.path);
    await target.parent.create(recursive: true);
    await _requireUnlinkedRestoreSource(target.path);
    await bytes.copyTo(target, check: check);
  }

  BackupBlob? _projectArchiveData(
    Map<String, BackupBlob> archive,
    String oldPath,
  ) {
    final exact = archive[BackupOwnedPaths.projectSourceKey(oldPath)];
    if (exact != null) return exact;
    final normalizedOldPath = oldPath.replaceAll('\\', '/');
    final suffixMatches = archive.entries
        .where((entry) {
          final safeRelativePath = _safeRestoreRelativePath(entry.key);
          if (safeRelativePath == null) return false;
          final relativePath = safeRelativePath.replaceAll('\\', '/');
          return normalizedOldPath == relativePath ||
              normalizedOldPath.endsWith('/$relativePath');
        })
        .toList(growable: false);
    if (suffixMatches.length == 1) return suffixMatches.single.value;

    final basename = portableRestoreBasename(oldPath);
    final basenameMatches = archive.entries
        .where(
          (entry) =>
              _safeRestoreRelativePath(entry.key) != null &&
              portableRestoreBasename(entry.key) == basename,
        )
        .toList(growable: false);
    return basenameMatches.length == 1 ? basenameMatches.single.value : null;
  }

  String _safeOwnedFileName(
    String preferred,
    String fallbackPath, {
    required String stableFallback,
  }) {
    final source = preferred.trim().isEmpty ? fallbackPath : preferred;
    final candidate = portableRestoreBasename(source);
    final sanitized = candidate.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final hasUnsafeTrailingComponent = RegExp(r'[. ]$').hasMatch(candidate);
    final reservedStem = sanitized.split('.').first.toUpperCase();
    final isWindowsReserved =
        const {'CON', 'PRN', 'AUX', 'NUL'}.contains(reservedStem) ||
        RegExp(r'^(COM|LPT)[1-9]$').hasMatch(reservedStem);
    if (sanitized.isEmpty ||
        sanitized == '.' ||
        sanitized == '..' ||
        hasUnsafeTrailingComponent ||
        isWindowsReserved) {
      final extension = p.posix.extension(candidate);
      final portableExtension =
          RegExp(r'^\.[A-Za-z0-9_-]{1,16}$').hasMatch(extension)
          ? extension
          : '';
      return '$stableFallback$portableExtension';
    }
    return sanitized;
  }

  Future<void> _deleteRestoreDirectories(
    Iterable<Directory> directories, {
    bool preserveOriginalFailure = false,
  }) async {
    Object? failure;
    for (final directory in directories) {
      try {
        if (await directory.exists()) await directory.delete(recursive: true);
      } catch (error) {
        failure ??= error;
        AppLogger.instance.event(
          LogEvents.backupRestoreCleanupDegraded,
          fields: {'phase': LogValue.token('restore_stage_cleanup')},
          error: error,
        );
      }
    }
    if (failure != null && !preserveOriginalFailure) {
      throw BackupException(
        'Restore plaintext cleanup is incomplete; recovery must retry',
        BackupErrorType.fileAccessDenied,
        failure,
      );
    }
  }

  void _clearSyncKeyAfterRestore(_BackupOperationContext operation) {
    try {
      operation.clearSyncKey();
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.backupRestoreCleanupDegraded,
        fields: {'phase': LogValue.token('sync_key')},
        error: error,
      );
    }
  }

  void _validatePreferences(Map<String, dynamic> preferences) {
    if (preferences.containsKey(ThemePreferenceFormat.key) &&
        !ThemePreferenceFormat.isValid(
          preferences[ThemePreferenceFormat.key],
        )) {
      throw const BackupException(
        'Backup contains unsupported preference data',
        BackupErrorType.corruptedBackup,
      );
    }
    for (final entry in preferences.entries) {
      // Older archives exported this installation identity. Accept its old
      // type for compatibility; the portable allowlist never applies it.
      if (entry.key == 'analytics_device_id' && entry.value is String) {
        AppLogger.instance.event(
          LogEvents.backupRestoreProgress,
          fields: {
            'phase': LogValue.token('analytics_identity_preserved'),
            'count': LogValue.count(1),
          },
        );
        continue;
      }
      if (!BackupService._isSupportedPreferenceEntry(entry) &&
          !BackupService._isLegacyDeviceAppLockPreferenceEntry(entry)) {
        throw const BackupException(
          'Backup contains unsupported preference data',
          BackupErrorType.corruptedBackup,
        );
      }
    }
  }

  Object? _copyPreferenceValue(Object? value) {
    return value is List<String> ? List<String>.of(value) : value;
  }

  Future<bool> _setPreferenceValue(
    BackupPreferenceStore store,
    String key,
    Object value,
  ) {
    return switch (value) {
      bool() => store.setBool(key, value),
      int() => store.setInt(key, value),
      double() => store.setDouble(key, value),
      String() => store.setString(key, value),
      List<String>() => store.setStringList(key, List<String>.of(value)),
      _ => Future<bool>.value(false),
    };
  }

  void _requirePreferenceMutation(bool success) {
    if (!success) {
      throw const BackupException(
        'Local preferences could not be restored',
        BackupErrorType.fileAccessDenied,
      );
    }
  }

  Future<Map<String, String>> _decryptApiKeys(
    String encryptedApiKeys,
    String securityKey,
  ) {
    return _encryptionService.decryptApiKeys(
      encryptedData: encryptedApiKeys,
      securityKey: securityKey,
    );
  }

  Map<String, String> _decodePlainApiKeys(String apiKeysJson) {
    try {
      final decoded = jsonDecode(apiKeysJson);
      if (decoded is! Map<String, dynamic>) {
        throw const BackupException(
          'Backup contains invalid API key data',
          BackupErrorType.corruptedBackup,
        );
      }
      final keys = <String, String>{};
      for (final entry in decoded.entries) {
        if (entry.value is! String) {
          throw const BackupException(
            'Backup contains invalid API key data',
            BackupErrorType.corruptedBackup,
          );
        }
        keys[entry.key] = entry.value as String;
      }
      return keys;
    } on BackupException {
      rethrow;
    } catch (_) {
      throw const BackupException(
        'Backup contains invalid API key data',
        BackupErrorType.corruptedBackup,
      );
    }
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
