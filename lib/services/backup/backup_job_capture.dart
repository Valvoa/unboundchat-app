// SPDX-License-Identifier: MIT
part of 'backup_job_engine.dart';

extension BackupJobCapture on BackupJobEngine {
  /// Create a backup with the specified options
  /// If [securityKey] is null or empty, creates an unencrypted backup
  /// [customPath] allows specifying a custom backup directory (desktop only)
  Future<BackupResult> createBackup({
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    BackupOptions options = BackupOptions.all,
    BackupProgressCallback? onProgress,
    String? customPath,
    BackupCancellationToken? cancellationToken,
  }) async {
    BackupJobOperation? operation;
    Directory? payloadDirectory;
    File? unpublishedFile;
    final operationProgress = _backupProgressCallback(
      cancellationToken,
      onProgress,
    );
    final encrypt =
        keyMaterial != null || (securityKey != null && securityKey.isNotEmpty);
    var effectiveKeyMaterial = keyMaterial;
    final totalStopwatch = Stopwatch()..start();
    final stageStopwatch = Stopwatch();
    var stage = 'preparing';

    AppLogger.instance.event(
      LogEvents.backupCreateProgress,
      fields: {
        'phase': LogValue.token('started'),
        'encrypted': LogValue.flag(encrypt),
        'apiKeys': LogValue.flag(options.includeApiKeys),
        'attachments': LogValue.flag(options.includeAttachments),
        'settings': LogValue.flag(options.includeSettings),
      },
    );

    try {
      _throwIfBackupCancelled(cancellationToken);
      operation = _beginOperation();
      if (encrypt && effectiveKeyMaterial == null) {
        stage = 'key_material';
        effectiveKeyMaterial = await _encryptionService
            .createKeyMaterialFromPassphrase(securityKey!);
        _throwIfBackupCancelled(cancellationToken);
      }
      final recordAnalytics = _capture.readAnalyticsCallback();
      operationProgress?.call(
        const BackupProgress(stage: BackupStage.preparing, progress: 0.0),
      );

      stage = 'payload_staging';
      payloadDirectory = await _createOperationTempDirectory(
        operation,
        'capture',
      );
      final payload = payloadDirectory;
      void check() {
        _throwIfBackupCancelled(cancellationToken);
        _requireCurrentOperation(operation!);
      }

      stage = 'destination';
      final destination = await _fileService.getBackupDirectory(
        customPath: customPath,
      );
      final captureOperation = operation;
      late BackupManifest manifest;
      late BackupStatistics stats;
      List<({int attachmentId, int expectedBytes, int actualBytes})>
      skippedAttachmentIntegrity = const [];
      Future<BackupArchiveSource> buildArchive(BackupDataKeyScope? keys) async {
        // Gather data to backup
        stageStopwatch.start();
        stage = 'database_export';
        final snapshot = await _exportDatabase(
          captureOperation,
          options,
          operationProgress,
          keys: keys,
          payloadDirectory: payload,
          check: check,
        );
        _throwIfBackupCancelled(cancellationToken);
        _requireCurrentOperation(captureOperation);
        stageStopwatch.stop();
        AppLogger.instance.event(
          LogEvents.backupCreateProgress,
          fields: {
            'phase': LogValue.token('database_exported'),
            'byteCount': LogValue.count(snapshot.databaseData.length),
            'elapsedMs': LogValue.elapsed(stageStopwatch.elapsed),
          },
        );

        // Only include API keys if encrypting (they contain sensitive data)
        stageStopwatch.reset();
        stageStopwatch.start();
        stage = 'api_keys_export';
        final apiKeys = (options.includeApiKeys && encrypt)
            ? await _exportApiKeys(captureOperation, operationProgress)
            : '';
        _throwIfBackupCancelled(cancellationToken);
        stageStopwatch.stop();
        if (apiKeys.isNotEmpty) {
          AppLogger.instance.event(
            LogEvents.backupCreateProgress,
            fields: {
              'phase': LogValue.token('api_keys_exported'),
              'encrypted': LogValue.flag(true),
              'elapsedMs': LogValue.elapsed(stageStopwatch.elapsed),
            },
          );
        }

        stageStopwatch.reset();
        stageStopwatch.start();
        stage = 'preferences_export';
        final preferences = options.includeSettings
            ? await _exportPreferences(captureOperation, operationProgress)
            : <String, dynamic>{};
        _throwIfBackupCancelled(cancellationToken);
        stageStopwatch.stop();
        AppLogger.instance.event(
          LogEvents.backupCreateProgress,
          fields: {
            'phase': LogValue.token('preferences_exported'),
            'count': LogValue.count(preferences.length),
            'elapsedMs': LogValue.elapsed(stageStopwatch.elapsed),
          },
        );

        stageStopwatch.reset();
        stageStopwatch.start();
        stage = 'source_files';
        final exportedSources = options.includeAttachments
            ? await _exportBackupSources(
                captureOperation,
                snapshot.attachments,
                snapshot.projectVaultPaths,
                operationProgress,
                directory: Directory(p.join(payload.path, 'sources')),
                check: check,
                reservedBytes:
                    snapshot.databaseData.length +
                    snapshot.workspaceBlobs.values.fold<int>(
                      0,
                      (sum, bytes) => sum + bytes.length,
                    ) +
                    snapshot.media.values.fold<int>(
                      0,
                      (sum, data) => sum + data.length,
                    ),
              )
            : (
                attachments: <String, BackupBlob>{},
                projectVaultFiles: <String, BackupBlob>{},
                skippedAttachmentIntegrity:
                    <
                      ({int attachmentId, int expectedBytes, int actualBytes})
                    >[],
              );
        _throwIfBackupCancelled(cancellationToken);
        final attachments = exportedSources.attachments;
        skippedAttachmentIntegrity = exportedSources.skippedAttachmentIntegrity;
        final projectVaultFiles = exportedSources.projectVaultFiles;
        stage = 'agent_files';
        final agentFiles = await _exportAgentFiles(
          captureOperation,
          snapshot.agentPaths,
          directory: Directory(p.join(payload.path, 'agents')),
          check: check,
          reservedBytes:
              snapshot.databaseData.length +
              snapshot.workspaceBlobs.values.fold<int>(
                0,
                (sum, bytes) => sum + bytes.length,
              ) +
              snapshot.media.values.fold<int>(
                0,
                (sum, data) => sum + data.length,
              ) +
              attachments.values.fold<int>(
                0,
                (sum, data) => sum + data.length,
              ) +
              projectVaultFiles.values.fold<int>(
                0,
                (sum, data) => sum + data.length,
              ),
        );
        _requireCurrentOperation(captureOperation);
        stageStopwatch.stop();
        int attachmentsSize = 0;
        for (final data in attachments.values) {
          attachmentsSize += data.length;
        }
        int projectVaultSize = 0;
        for (final data in projectVaultFiles.values) {
          projectVaultSize += data.length;
        }
        AppLogger.instance.event(
          LogEvents.backupCreateProgress,
          fields: {
            'phase': LogValue.token('files_exported'),
            'count': LogValue.count(
              attachments.length + projectVaultFiles.length,
            ),
            'byteCount': LogValue.count(attachmentsSize + projectVaultSize),
            'elapsedMs': LogValue.elapsed(stageStopwatch.elapsed),
          },
        );

        // Calculate checksums
        stageStopwatch.reset();
        stageStopwatch.start();
        stage = 'checksums';
        final checksums = <String, String>{};
        final agentFileHashes = <String, String>{};
        checksums['database'] = 'sha256:${snapshot.databaseData.digest}';
        _throwIfBackupCancelled(cancellationToken);

        for (final entry in attachments.entries) {
          checksums['attachments/${entry.key}'] =
              'sha256:${entry.value.digest}';
          _throwIfBackupCancelled(cancellationToken);
        }
        for (final entry in projectVaultFiles.entries) {
          checksums['project_vaults/${entry.key}'] =
              'sha256:${entry.value.digest}';
          _throwIfBackupCancelled(cancellationToken);
        }
        for (final entry in agentFiles.entries) {
          agentFileHashes[entry.key] = entry.value.digest;
          _throwIfBackupCancelled(cancellationToken);
        }
        _requireCurrentOperation(captureOperation);
        stageStopwatch.stop();
        AppLogger.instance.event(
          LogEvents.backupCreateProgress,
          fields: {
            'phase': LogValue.token('checksums_calculated'),
            'count': LogValue.count(checksums.length),
            'elapsedMs': LogValue.elapsed(stageStopwatch.elapsed),
          },
        );

        // Get device and app info
        stage = 'metadata';
        final deviceInfo = await _getDeviceInfo();
        _throwIfBackupCancelled(cancellationToken);
        final packageInfo = await PackageInfo.fromPlatform();
        _throwIfBackupCancelled(cancellationToken);
        _requireCurrentOperation(captureOperation);

        stats = snapshot.statistics.copyWithAttachmentData(
          attachments: attachments,
          projectVaultFiles: projectVaultFiles,
        );

        // Create manifest
        manifest = BackupManifest(
          version: BackupManifest.currentVersion,
          appVersion: packageInfo.version,
          createdAt: DateTime.now(),
          deviceId: deviceInfo['deviceId'],
          deviceName: deviceInfo['deviceName'],
          platform: Platform.operatingSystem,
          // Old clients reject schema markers above 7 before restoring rows.
          schemaVersion: 8,
          statistics: stats,
          encryption: encrypt
              ? _encryptionService.createWrappedEncryptionInfo(
                  effectiveKeyMaterial!,
                )
              : null,
          checksums: checksums,
          agentFileHashes: agentFileHashes,
          workspaceFiles: snapshot.workspaceEntries,
          settingsIncluded: options.includeSettings,
          hermesMedia: snapshot.mediaPromises,
        );

        operationProgress?.call(
          const BackupProgress(
            stage: BackupStage.creatingArchive,
            progress: 0.0,
          ),
        );

        // Create ZIP archive
        stageStopwatch.reset();
        stageStopwatch.start();
        final archiveData = BackupArchiveSource(
          manifest: manifest,
          directory: payload,
          files: {
            BackupFileService.databaseFileName: snapshot.databaseData,
            for (final entry in attachments.entries)
              'attachments/${entry.key}': entry.value,
            for (final entry in projectVaultFiles.entries)
              'project_vaults/${entry.key}': entry.value,
            for (final entry in snapshot.media.entries)
              'hermes_media/${entry.key}': entry.value,
            for (final entry in agentFiles.entries)
              '${BackupFileService.agentFilesFolder}/${entry.key}': entry.value,
            for (final entry in snapshot.workspaceBlobs.entries)
              'workspace_v2/${entry.key}': entry.value,
          },
          encryptedApiKeys: apiKeys,
          preferences: preferences,
        );
        // ZIP metadata is bounded to three 8 MiB records plus ZIP directory
        // and record framing (including 8192 maximum-length paths). Staged payloads already exist at this point.
        stage = 'archive_preflight';
        await BackupStorageCapacity.require(
          destination,
          archiveData.files.values.fold<int>(
                    0,
                    (sum, blob) => sum + blob.length,
                  ) *
                  1001 ~/
                  1000 +
              64 * 1024 * 1024,
        );
        _throwIfBackupCancelled(cancellationToken);
        _requireCurrentOperation(captureOperation);
        stageStopwatch.stop();
        AppLogger.instance.event(
          LogEvents.backupCreateProgress,
          fields: {
            'phase': LogValue.token('archive_prepared'),
            'byteCount': LogValue.count(
              archiveData.files.values.fold<int>(
                0,
                (sum, blob) => sum + blob.length,
              ),
            ),
            'elapsedMs': LogValue.elapsed(stageStopwatch.elapsed),
          },
        );

        if (encrypt) {
          operationProgress?.call(
            const BackupProgress(stage: BackupStage.encrypting, progress: 0.0),
          );
          stageStopwatch
            ..reset()
            ..start();
        }
        stage = encrypt ? 'encryption' : 'archive_write';
        return archiveData;
      }

      stage = 'publication_staging';
      final fileName = await _fileService.generateBackupFileName();
      try {
        await _fileService.cleanupStaleBackupStages(destination);
      } catch (error) {
        // Stale publication cleanup debt must not block a new export.
        AppLogger.instance.event(
          LogEvents.backupLocalCleanupDegraded,
          fields: {
            'reason': LogValue.token(BackupCleanupReason.publicationStage.name),
            'failureType': LogValue.errorType(error),
          },
        );
      }
      check();
      final staging = await _fileService.createPublicationStage(destination);
      unpublishedFile = File(p.join(staging.path, fileName));
      late File file;
      late int finalSize;
      try {
        if (encrypt) {
          await _encryptionService.createWrappedEncryptedBackupStreamScoped(
            keyMaterial: effectiveKeyMaterial!,
            target: unpublishedFile,
            buildArchive: buildArchive,
            check: check,
          );
        } else {
          await _encryptionService.createUnencryptedBackupStream(
            archive: await buildArchive(null),
            target: unpublishedFile,
            check: check,
          );
        }
        finalSize = await unpublishedFile.length();
        stage = 'payload_cleanup';
        await _deleteTemporaryDirectory(payload);
        payloadDirectory = null;
        check();
        stage = 'publication';
        file = await unpublishedFile.rename(p.join(destination.path, fileName));
        unpublishedFile = null;
      } finally {
        await BackupBlob.cleanupDirectory(
          staging,
          reason: BackupCleanupReason.publicationStage,
        );
      }

      onProgress?.call(
        const BackupProgress(stage: BackupStage.complete, progress: 1.0),
      );

      totalStopwatch.stop();
      AppLogger.instance.event(
        LogEvents.backupCreateOk,
        fields: {
          'byteCount': LogValue.count(finalSize),
          'elapsedMs': LogValue.elapsed(totalStopwatch.elapsed),
        },
      );
      AppLogger.instance.event(
        LogEvents.backupCreateObserved,
        fields: {
          'conversationCount': LogValue.count(stats.conversationsCount),
          'messageCount': LogValue.count(stats.messagesCount),
          'attachmentCount': LogValue.count(stats.attachmentsCount),
        },
      );

      // The analytics service was captured with the operation's starting graph.
      recordAnalytics();

      return BackupResult.success(
        filePath: file.path,
        manifest: manifest,
        skippedAttachmentIntegrity: skippedAttachmentIntegrity,
      );
    } catch (e, stackTrace) {
      // Capture has no restore journal. Join owned plaintext cleanup before
      // settling failure; OS cleanup debt remains visible for startup recovery.
      final failedPayload = payloadDirectory;
      payloadDirectory = null;
      if (failedPayload != null && await failedPayload.exists()) {
        try {
          await _deleteTemporaryDirectory(failedPayload);
        } catch (cleanupError, cleanupStack) {
          AppLogger.instance.event(
            LogEvents.backupRestoreCleanupDegraded,
            fields: {'phase': LogValue.token('capture_temporary_files')},
            error: cleanupError,
            stackTrace: cleanupStack,
          );
          AppLogger.instance.event(
            LogEvents.backupCreateFailed,
            fields: {'stage': LogValue.token('payload_cleanup')},
            error: cleanupError,
            stackTrace: cleanupStack,
          );
          return BackupResult.failure(
            'Temporary backup data could not be removed securely',
            BackupErrorType.fileAccessDenied,
          );
        }
      }
      totalStopwatch.stop();
      AppLogger.instance.event(
        e is BackupException && e.type == BackupErrorType.cancelled
            ? LogEvents.backupCreateCancelled
            : LogEvents.backupCreateFailed,
        fields: {
          'stage': LogValue.token(stage),
          'elapsedMs': LogValue.elapsed(totalStopwatch.elapsed),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      onProgress?.call(
        const BackupProgress(stage: BackupStage.failed, progress: 0.0),
      );

      final type = BackupStorageCapacity.errorType(
        e,
        e is BackupException ? e.type : BackupErrorType.unknown,
      );
      return BackupResult.failure(
        e is BackupException ? e.message : e.toString(),
        type,
      );
    } finally {
      operation?.releaseLease();
    }
  }

  Future<
    ({Map<String, BackupBlob> files, List<HermesMediaBackupEntry> promises})
  >
  _captureSnapshotMedia(
    AppDatabase snapshotDb,
    BackupJobOperation operation,
    BackupOptions options,
    BackupDataKeyScope? keys, {
    required int reservedBytes,
    required Directory directory,
    required void Function() check,
  }) async {
    // Snapshot ownership is authoritative; live rows may not widen this set.
    if (!options.includeConversations) {
      await snapshotDb.customStatement('DELETE FROM hermes_message_media');
    }
    await snapshotDb.customStatement(
      'DELETE FROM hermes_media_assets WHERE NOT EXISTS '
      '(SELECT 1 FROM hermes_message_media m WHERE m.asset_id=hermes_media_assets.asset_id '
      'AND m.asset_generation=hermes_media_assets.generation)',
    );
    final rows = await snapshotDb
        .customSelect(
          'SELECT asset_id,generation FROM hermes_media_assets ORDER BY asset_id',
        )
        .get();
    final candidate = DriftHermesMessengerRepository(snapshotDb);
    final files = <String, BackupBlob>{};
    final promises = <HermesMediaBackupEntry>[];
    var remaining =
        BackupFileService.maximumDiskBackupSizeBytes - reservedBytes;
    Future<void> unavailable(
      HermesMediaAssetVersion version,
      HermesMediaReasonCode reason,
    ) => snapshotDb.customStatement(
      "UPDATE hermes_media_assets SET state='unavailable',reason_code=? "
      'WHERE asset_id=? AND generation=?',
      [reason.name, version.assetId, version.generation],
    );
    for (final row in rows) {
      _requireCurrentOperation(operation);
      final version = HermesMediaAssetVersion(
        row.read<String>('asset_id'),
        row.read<int>('generation'),
      );
      final asset = (await candidate.readMediaAsset(version))!;
      if (keys == null ||
          !options.includeAttachments ||
          asset.state != HermesMediaAssetState.ready) {
        await unavailable(version, HermesMediaReasonCode.unavailable);
        continue;
      }
      if (files.length >= 8188 ||
          asset.size! + 32 * ((asset.size! + 262143) ~/ 262144) + 128 >
              remaining) {
        throw const BackupException(
          'Backup media exceeded the capture budget',
          BackupErrorType.sizeLimitExceeded,
        );
      }
      final vault = _capture.readMediaVault();
      if (vault == null) {
        throw StateError('Backup media requires an authenticated vault');
      }
      HermesMediaReadLease? lease;
      try {
        lease = await vault.openVerifiedRead(version);
        final ciphertext = await const BackupMediaStreamCodec().encode(
          keys: keys,
          asset: asset,
          lease: lease,
          maximumBytes: remaining,
          target: File(p.join(directory.path, '${version.assetId}.uhb')),
          check: check,
        );
        _requireCurrentOperation(operation);
        files['${version.assetId}.uhb'] = ciphertext;
        promises.add(
          HermesMediaBackupEntry(
            assetId: version.assetId,
            generation: version.generation,
            path: 'hermes_media/${version.assetId}.uhb',
            encryptedSize: ciphertext.length,
            encryptedSha256: ciphertext.digest,
          ),
        );
        remaining -= ciphertext.length;
      } on HermesMediaUnavailableException {
        AppLogger.instance.event(
          LogEvents.storageHermesMediaDegraded,
          fields: {
            'phase': LogValue.token('backup_capture'),
            'reason': LogValue.token('missing'),
          },
        );
        await unavailable(version, HermesMediaReasonCode.missing);
      } on FileSystemException catch (error) {
        if (BackupStorageCapacity.isOutOfSpace(error)) {
          throw BackupException(
            'Not enough storage to capture backup media',
            BackupErrorType.insufficientStorage,
            error,
          );
        }
        AppLogger.instance.event(
          LogEvents.storageHermesMediaDegraded,
          fields: {
            'phase': LogValue.token('backup_capture'),
            'reason': LogValue.token('missing'),
          },
        );
        await unavailable(version, HermesMediaReasonCode.missing);
      } on FormatException {
        AppLogger.instance.event(
          LogEvents.storageHermesMediaDegraded,
          fields: {
            'phase': LogValue.token('backup_capture'),
            'reason': LogValue.token('integrity'),
          },
        );
        await unavailable(version, HermesMediaReasonCode.integrity);
      } finally {
        await lease?.close();
      }
    }
    return (files: files, promises: promises);
  }

  Future<_BackupSnapshot> _exportDatabase(
    BackupJobOperation operation,
    BackupOptions options,
    BackupProgressCallback? onProgress, {
    required BackupDataKeyScope? keys,
    required Directory payloadDirectory,
    required void Function() check,
  }) async {
    onProgress?.call(
      const BackupProgress(stage: BackupStage.exportingDatabase, progress: 0.0),
    );

    final db = operation.database;
    final tempDir = await _createOperationTempDirectory(operation, 'snapshot');
    final snapshotFile = File(p.join(tempDir.path, 'database.sqlite'));

    try {
      final liveFile = await AppDatabase.getDatabaseFile(
        identity: operation.identity,
      );
      // Committed pages may still live only in WAL. Counting both files
      // bounds snapshot, sanitation writes and the immutable captured copy.
      final sourceStats = [
        await liveFile.stat(),
        await File('${liveFile.path}-wal').stat(),
      ];
      final sourceBytes = sourceStats.fold<int>(
        0,
        (sum, stat) =>
            sum + (stat.type == FileSystemEntityType.file ? stat.size : 0),
      );
      await BackupStorageCapacity.require(tempDir, 3 * sourceBytes);
      await db.createConsistentSnapshot(snapshotFile);
      _requireCurrentOperation(operation);
      final metadata = await AppDatabase.editBackupSnapshot(snapshotFile, (
        snapshotDb,
      ) async {
        // The snapshot editor skips connection setup. Enable cascades and
        // erase freed payload bytes before any portable snapshot edits.
        await snapshotDb.customStatement('PRAGMA foreign_keys=ON');
        await snapshotDb.customStatement('PRAGMA secure_delete=ON');
        await snapshotDb.transaction(() async {
          _requireCurrentOperation(operation);
          if (options.includeConversations) {
            await _excludeWorkspaceToolCache(snapshotDb, check: check);
          }
          await stripDeviceLocalMessageAuthority(
            snapshotDb,
            requireCurrent: () => _requireCurrentOperation(operation),
          );
          // These rows name encrypted files and ownership on this device.
          // A restored database must not claim the source device's files.
          await snapshotDb.customStatement(
            'DELETE FROM runtime_v2_sync_aliases',
          );
          await snapshotDb.customStatement(
            'DELETE FROM runtime_v2_file_cleanup_intents',
          );
          await snapshotDb.customStatement(
            'DELETE FROM workspace_publication_stages',
          );
          await snapshotDb.customStatement(
            'DELETE FROM sync_generation_reconciliations',
          );
          await snapshotDb.customStatement(
            'UPDATE tasks SET reminder_notification_id = NULL',
          );
          await snapshotDb.customStatement('DELETE FROM private_file_leases');
          await snapshotDb.customStatement(
            'DELETE FROM private_file_operations',
          );
          await snapshotDb.customStatement(
            'DELETE FROM private_file_references',
          );
          await snapshotDb.customStatement('DELETE FROM private_file_objects');
          // Session transcripts and background work belong to this device.
          await snapshotDb.customStatement(
            'DELETE FROM agent_schedule_occurrences',
          );
          await snapshotDb.customStatement('DELETE FROM agent_learning_jobs');
          await snapshotDb.customStatement('DELETE FROM agent_sessions');
          await snapshotDb.customStatement('DELETE FROM agent_trace_records');
          await RestoredChatsHold.remove(snapshotDb);
          if (!options.includeConversations) {
            await snapshotDb.customStatement(
              "UPDATE agent_schedule_jobs SET paused = 1, "
              "paused_reason = 'conversation_deleted' "
              'WHERE conversation_id IS NOT NULL',
            );
            await snapshotDb.customStatement(
              "DELETE FROM workspace_files WHERE scope = 'chat'",
            );
            await snapshotDb.customStatement(
              'UPDATE tasks SET source_conversation_id = NULL',
            );
            await snapshotDb.customStatement(
              "DELETE FROM agent_memories "
              "WHERE conversation_id IS NOT NULL OR scope = 'conversation'",
            );
            await snapshotDb.customStatement(
              'UPDATE project_file_revisions SET agent_run_id = NULL',
            );
            await snapshotDb.customStatement(
              'DELETE FROM agent_artifact_revisions',
            );
            await snapshotDb.customStatement('DELETE FROM agent_run_steps');
            await snapshotDb.customStatement('DELETE FROM agent_run_sources');
            await snapshotDb.customStatement(
              'DELETE FROM agent_workspace_files',
            );
            await snapshotDb.customStatement('DELETE FROM agent_runs');
            await snapshotDb.customStatement('DELETE FROM attachments');
            await snapshotDb.customStatement('DELETE FROM citations');
            await snapshotDb.customStatement('DELETE FROM search_images');
            await snapshotDb.customStatement('DELETE FROM tool_data');
            await snapshotDb.customStatement('DELETE FROM messages');
            await snapshotDb.customStatement(
              'DELETE FROM conversation_preferences',
            );
            await snapshotDb.customStatement('DELETE FROM conversations');
          }
          if (!options.includeAttachments) {
            // Legacy restore requires a byte promise for every retained row.
            // Excluded files therefore cannot retain the parallel legacy rows.
            await snapshotDb.customStatement(
              'DELETE FROM agent_artifact_revisions',
            );
            await snapshotDb.customStatement(
              'DELETE FROM agent_workspace_files',
            );
          }
          if (!options.includeSystemPrompts) {
            await snapshotDb.customStatement(
              'UPDATE conversations SET system_prompt_id = NULL '
              'WHERE system_prompt_id IN '
              '(SELECT id FROM system_prompts WHERE is_built_in = 0)',
            );
            await snapshotDb.customStatement(
              'DELETE FROM system_prompts WHERE is_built_in = 0',
            );
          }
        });

        final media = await _captureSnapshotMedia(
          snapshotDb,
          operation,
          options,
          keys,
          reservedBytes: await snapshotFile.length(),
          directory: Directory(p.join(payloadDirectory.path, 'media')),
          check: check,
        );
        final attachmentRows = await snapshotDb
            .customSelect(
              'SELECT id, file_path, file_size FROM attachments ORDER BY id',
            )
            .get();
        final workspace = await _captureWorkspaceFiles(
          snapshotDb,
          operation,
          options,
          directory: Directory(p.join(payloadDirectory.path, 'workspace')),
          check: check,
          reservedBytes:
              await snapshotFile.length() +
              media.files.values.fold<int>(
                0,
                (sum, bytes) => sum + bytes.length,
              ),
        );
        final projectFileRows = await snapshotDb
            .customSelect(
              'SELECT file_path FROM project_files '
              'UNION SELECT file_path FROM project_file_revisions',
            )
            .get();
        final workspaceRows = await snapshotDb
            .customSelect(
              'SELECT id, file_path FROM agent_workspace_files ORDER BY id',
            )
            .get();
        final artifactRows = await snapshotDb
            .customSelect(
              'SELECT id, file_path FROM agent_artifact_revisions ORDER BY id',
            )
            .get();
        final statistics = _BackupSnapshotStatistics(
          foldersCount: await _readSnapshotCount(snapshotDb, 'folders'),
          systemPromptsCount: await _readSnapshotCount(
            snapshotDb,
            'system_prompts',
          ),
          conversationsCount: await _readSnapshotCount(
            snapshotDb,
            'conversations',
          ),
          messagesCount: await _readSnapshotCount(snapshotDb, 'messages'),
        );
        return _BackupSnapshotMetadata(
          workspaceBlobs: workspace.blobs,
          workspaceEntries: workspace.entries,
          media: media.files,
          mediaPromises: media.promises,
          attachments: [
            for (final row in attachmentRows)
              _SnapshotAttachment(
                id: row.read<int>('id'),
                filePath: row.read<String>('file_path'),
                fileSize: row.read<int>('file_size'),
              ),
          ],
          projectVaultPaths: {
            for (final row in projectFileRows) row.read<String>('file_path'),
          }.toList(growable: false),
          agentPaths: {
            for (final row in workspaceRows)
              'workspace-${row.read<int>('id')}': row.read<String>('file_path'),
            for (final row in artifactRows)
              'revision-${row.read<int>('id')}': row.read<String>('file_path'),
          },
          statistics: statistics,
        );
      });
      _requireCurrentOperation(operation);
      await AppDatabase.validateRestoreCandidate(
        snapshotFile,
        requireCurrentSchema: true,
      );
      _requireCurrentOperation(operation);
      final result = _BackupSnapshot(
        workspaceBlobs: metadata.workspaceBlobs,
        workspaceEntries: metadata.workspaceEntries,
        media: metadata.media,
        mediaPromises: metadata.mediaPromises,
        databaseData: await BackupBlob.capture(
          snapshotFile,
          File(p.join(payloadDirectory.path, 'database.sqlite')),
          check: check,
        ),
        attachments: metadata.attachments,
        projectVaultPaths: metadata.projectVaultPaths,
        agentPaths: metadata.agentPaths,
        statistics: metadata.statistics,
      );
      _requireCurrentOperation(operation);
      onProgress?.call(
        const BackupProgress(
          stage: BackupStage.exportingDatabase,
          progress: 1.0,
        ),
      );
      return result;
    } on BackupException {
      rethrow;
    } catch (error) {
      throw BackupException(
        'Database snapshot could not be created',
        BackupErrorType.databaseError,
        error,
      );
    } finally {
      if (await tempDir.exists()) {
        try {
          await _deleteTemporaryDirectory(tempDir);
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.backupRestoreCleanupDegraded,
            fields: {'phase': LogValue.token('snapshot_temporary_file')},
            error: error,
          );
          throw const BackupException(
            'Temporary database snapshot could not be removed securely',
            BackupErrorType.fileAccessDenied,
          );
        }
      }
    }
  }

  Future<void> _excludeWorkspaceToolCache(
    AppDatabase snapshot, {
    required void Function() check,
  }) async {
    int? afterId;
    while (true) {
      check();
      final rows = await snapshot
          .customSelect(
            'SELECT id, scope, conversation_id, file_uuid, storage_path '
            "FROM workspace_files WHERE scope = 'chat' AND conversation_id IS NOT NULL "
            '${afterId == null ? '' : 'AND id > ? '}ORDER BY id LIMIT 256',
            variables: [if (afterId != null) Variable<int>(afterId)],
          )
          .get();
      if (rows.isEmpty) return;
      for (final row in rows) {
        check();
        if (isWorkspaceToolCacheHead(
          scope: row.read<String>('scope'),
          conversationId: row.readNullable<int>('conversation_id'),
          fileUuid: row.read<String>('file_uuid'),
          storagePath: row.read<String>('storage_path'),
        )) {
          // Revisions cascade from their owning head in this snapshot.
          await snapshot.customStatement(
            'DELETE FROM workspace_files WHERE id = ?',
            [row.read<int>('id')],
          );
        }
      }
      afterId = rows.last.read<int>('id');
    }
  }

  static Future<int> _readSnapshotCount(
    AppDatabase database,
    String table,
  ) async {
    final row = await database
        .customSelect('SELECT COUNT(*) AS row_count FROM $table')
        .getSingle();
    return row.read<int>('row_count');
  }

  Future<String> _exportApiKeys(
    BackupJobOperation operation,
    BackupProgressCallback? onProgress,
  ) async {
    onProgress?.call(
      const BackupProgress(stage: BackupStage.exportingApiKeys, progress: 0.0),
    );

    final keys = await _secureStorage.exportAllApiKeys();
    _requireCurrentOperation(operation);
    onProgress?.call(
      const BackupProgress(stage: BackupStage.exportingApiKeys, progress: 1.0),
    );
    return keys.isEmpty ? '' : jsonEncode(keys);
  }

  Future<Map<String, dynamic>> _exportPreferences(
    BackupJobOperation operation,
    BackupProgressCallback? onProgress,
  ) async {
    onProgress?.call(
      const BackupProgress(
        stage: BackupStage.exportingPreferences,
        progress: 0.0,
      ),
    );

    final data = await ThemePreferenceFormat.serialize(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      _requireCurrentOperation(operation);
      final snapshot = <String, dynamic>{};

      for (final key in _capture.preferenceKeys) {
        final value = prefs.get(
          _capture.preferenceStorageKey(operation.identity, key),
        );
        if (value != null) {
          snapshot[key] = value;
        }
      }

      // Carry the effective answer so an old crash-only refusal travels too.
      final reporting = BackupReportingChoice.exported(
        snapshot[BackupReportingChoice.key],
        prefs.get(BackupReportingChoice.unconfirmedYesKey),
        prefs.get(BackupReportingChoice.legacyCrashOnlyKey),
      );
      snapshot.remove(BackupReportingChoice.key);
      if (reporting != null) snapshot[BackupReportingChoice.key] = reporting;

      snapshot.remove(ThemePreferenceFormat.legacyKey);
      snapshot.remove(ThemePreferenceFormat.legacyMarker);
      snapshot.addAll(
        ThemePreferenceFormat.toBackup(
          ThemePreferenceFormat.read(
            prefs.get(ThemePreferenceFormat.key),
            prefs.get(ThemePreferenceFormat.legacyKey),
            prefs.get(ThemePreferenceFormat.legacyMarker),
          ),
          _capture.platformBrightness,
        ),
      );

      return snapshot;
    });

    _requireCurrentOperation(operation);
    onProgress?.call(
      const BackupProgress(
        stage: BackupStage.exportingPreferences,
        progress: 1.0,
      ),
    );

    return data;
  }

  Future<
    ({
      Map<String, BackupBlob> attachments,
      Map<String, BackupBlob> projectVaultFiles,
      List<({int attachmentId, int expectedBytes, int actualBytes})>
      skippedAttachmentIntegrity,
    })
  >
  _exportBackupSources(
    BackupJobOperation operation,
    List<_SnapshotAttachment> attachmentRows,
    List<String> projectVaultPaths,
    BackupProgressCallback? onProgress, {
    int reservedBytes = 0,
    required Directory directory,
    required void Function() check,
  }) async {
    onProgress?.call(
      const BackupProgress(
        stage: BackupStage.packingAttachments,
        progress: 0.0,
      ),
    );

    final attachmentRoot = await AppDirectories.getAttachmentsDirectory(
      identity: operation.identity,
    );
    final skippedSources = <({String reason, String kind}), int>{};
    final sourceFiles = <String, File>{};
    final attachmentBySourceKey = <String, _SnapshotAttachment>{};
    final vaultLocatorByKey = <String, String>{};
    for (final attachment in attachmentRows) {
      _requireCurrentOperation(operation);
      final source = await _legacySource(
        operation,
        attachmentRoot,
        attachment.filePath,
        'attachment',
        skippedSources,
      );
      if (source == null) continue;
      final file = File(source.path);
      if (await file.exists()) {
        final key =
            '${BackupFileService.attachmentsFolder}/'
            'by-id-${attachment.id}';
        sourceFiles[key] = file;
        attachmentBySourceKey[key] = attachment;
      }
      _requireCurrentOperation(operation);
    }

    final vaultRoot = await AppDirectories.getProjectVaultsDirectory(
      identity: operation.identity,
    );
    _requireCurrentOperation(operation);
    for (final path in projectVaultPaths) {
      _requireCurrentOperation(operation);
      final source = await _legacySource(
        operation,
        vaultRoot,
        path,
        'project_vault',
        skippedSources,
      );
      if (source == null) continue;
      final relativePath = _safeRestoreRelativePath(source.relative);
      if (relativePath != null) {
        var key = '${BackupFileService.projectVaultsFolder}/$relativePath';
        // A retained shared path and a new account path can share a name.
        if (vaultLocatorByKey.containsKey(key)) {
          final previousLocator = vaultLocatorByKey[key]!;
          final previous = sourceFiles.remove(key);
          if (previous != null) {
            sourceFiles['${BackupFileService.projectVaultsFolder}/'
                    '${BackupOwnedPaths.projectSourceKey(previousLocator)}'] =
                previous;
          }
          key =
              '${BackupFileService.projectVaultsFolder}/'
              '${BackupOwnedPaths.projectSourceKey(path)}';
        } else {
          vaultLocatorByKey[key] = path;
        }
        sourceFiles[key] = File(source.path);
      }
      _requireCurrentOperation(operation);
    }

    for (final entry in skippedSources.entries) {
      AppLogger.instance.event(
        LogEvents.backupSourceSkippedDegraded,
        fields: {
          'reason': LogValue.token(entry.key.reason),
          'sourceKind': LogValue.token(entry.key.kind),
          'count': LogValue.count(entry.value),
        },
      );
    }

    final sourceData = await _fileService.stageSourceFiles(
      sourceFiles,
      directory,
      check: check,
      onProgress: onProgress,
    );
    _requireCurrentOperation(operation);
    final attachments = <String, BackupBlob>{};
    final projectVaultFiles = <String, BackupBlob>{};
    final skippedAttachmentIntegrity =
        <({int attachmentId, int expectedBytes, int actualBytes})>[];
    const attachmentPrefix = '${BackupFileService.attachmentsFolder}/';
    const projectPrefix = '${BackupFileService.projectVaultsFolder}/';
    for (final entry in sourceData.entries) {
      if (entry.key.startsWith(attachmentPrefix)) {
        final attachment = attachmentBySourceKey[entry.key]!;
        // Only an EMPTY file whose row records real content is left out:
        // dropping it loses nothing. Any other size difference keeps the
        // bytes, because older rows (and voice notes saved before their size
        // was measured) can legitimately record a different or zero size.
        if (attachment.fileSize > 0 && entry.value.isEmpty) {
          skippedAttachmentIntegrity.add((
            attachmentId: attachment.id,
            expectedBytes: attachment.fileSize,
            actualBytes: entry.value.length,
          ));
          continue;
        }
        attachments[entry.key.substring(attachmentPrefix.length)] = entry.value;
      } else if (entry.key.startsWith(projectPrefix)) {
        projectVaultFiles[entry.key.substring(projectPrefix.length)] =
            entry.value;
      }
    }
    if (skippedAttachmentIntegrity.isNotEmpty) {
      AppLogger.instance.event(
        LogEvents.backupAttachmentIntegrityDegraded,
        fields: {
          'count': LogValue.count(skippedAttachmentIntegrity.length),
          'expectedByteCount': LogValue.count(
            skippedAttachmentIntegrity.fold<int>(
              0,
              (sum, item) => sum + item.expectedBytes,
            ),
          ),
          'actualByteCount': LogValue.count(
            skippedAttachmentIntegrity.fold<int>(
              0,
              (sum, item) => sum + item.actualBytes,
            ),
          ),
        },
      );
    }
    return (
      attachments: attachments,
      projectVaultFiles: projectVaultFiles,
      skippedAttachmentIntegrity: skippedAttachmentIntegrity,
    );
  }

  // Match native capture's partition and link policy, including the guest
  // roots whose accounts child belongs to signed-in partitions.
  Future<String> _requireOwnedLegacySource(
    BackupJobOperation operation,
    Directory root,
    String source,
  ) async {
    final literalRoot = p.normalize(root.absolute.path);
    final normalized = await BackupOwnedPaths.platformPath(source);
    final accounts = p.join(literalRoot, 'accounts');
    if (!p.isWithin(literalRoot, normalized) ||
        operation.identity.isGuest &&
            (p.equals(accounts, normalized) ||
                p.isWithin(accounts, normalized))) {
      throw const BackupException(
        'Workspace source bytes escape their partition',
        BackupErrorType.fileAccessDenied,
      );
    }
    await BackupOwnedPaths.requireUnlinked(normalized);
    // Missing ordinary attachments have always been optional. Resolve existing
    // files after checking every component, preserving missing-leaf behavior.
    if (await File(normalized).exists()) {
      final canonicalRoot = await root.resolveSymbolicLinks();
      final canonicalSource = await File(normalized).resolveSymbolicLinks();
      if (!p.isWithin(canonicalRoot, canonicalSource)) {
        throw const BackupException(
          'Workspace source bytes escape their partition',
          BackupErrorType.fileAccessDenied,
        );
      }
    }
    _requireCurrentOperation(operation);
    return normalized;
  }

  Future<Map<String, BackupBlob>> _exportAgentFiles(
    BackupJobOperation operation,
    Map<String, String> paths, {
    required int reservedBytes,
    required Directory directory,
    required void Function() check,
  }) async {
    if (paths.isEmpty) return {};
    final root = await AppDirectories.getAgentWorkspacesDirectory(
      identity: operation.identity,
    );
    final canonicalRoot = await root.resolveSymbolicLinks();
    final files = <String, File>{};
    for (final entry in paths.entries) {
      _requireCurrentOperation(operation);
      final file = File(
        await _requireOwnedLegacySource(operation, root, entry.value),
      );
      String canonicalFile;
      try {
        canonicalFile = await file.resolveSymbolicLinks();
      } on FileSystemException catch (error) {
        throw BackupException(
          'Agent file is missing from backup source',
          BackupErrorType.fileAccessDenied,
          error,
        );
      }
      if (!p.isWithin(canonicalRoot, canonicalFile)) {
        throw const BackupException(
          'Agent file is outside its workspace',
          BackupErrorType.fileAccessDenied,
        );
      }
      files[entry.key] = file;
    }
    return _fileService.stageSourceFiles(files, directory, check: check);
  }

  Future<Map<String, String?>> _getDeviceInfo() async {
    final deviceInfo = DeviceInfoPlugin();
    String? deviceId;
    String? deviceName;

    try {
      if (Platform.isAndroid) {
        final info = await deviceInfo.androidInfo;
        deviceId = info.id;
        deviceName = '${info.brand} ${info.model}';
      } else if (Platform.isIOS) {
        final info = await deviceInfo.iosInfo;
        deviceId = info.identifierForVendor;
        deviceName = info.name;
      } else if (Platform.isWindows) {
        final info = await deviceInfo.windowsInfo;
        deviceId = info.deviceId;
        deviceName = info.computerName;
      } else if (Platform.isMacOS) {
        final info = await deviceInfo.macOsInfo;
        deviceId = info.systemGUID;
        deviceName = info.computerName;
      } else if (Platform.isLinux) {
        final info = await deviceInfo.linuxInfo;
        deviceId = info.machineId;
        deviceName = info.name;
      }
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupDeviceInfoFailed,
        error: e,
        localErrorDetail: true,
      );
    }

    return {'deviceId': deviceId, 'deviceName': deviceName};
  }
}

final class _BackupSnapshot {
  const _BackupSnapshot({
    required this.databaseData,
    required this.workspaceBlobs,
    required this.workspaceEntries,
    required this.attachments,
    required this.projectVaultPaths,
    required this.agentPaths,
    required this.statistics,
    required this.media,
    required this.mediaPromises,
  });

  final BackupBlob databaseData;
  final Map<String, BackupBlob> workspaceBlobs;
  final Map<String, BackupWorkspaceEntry> workspaceEntries;
  final List<_SnapshotAttachment> attachments;
  final List<String> projectVaultPaths;
  final Map<String, String> agentPaths;
  final _BackupSnapshotStatistics statistics;
  final Map<String, BackupBlob> media;
  final List<HermesMediaBackupEntry> mediaPromises;
}

final class _BackupSnapshotMetadata {
  const _BackupSnapshotMetadata({
    required this.attachments,
    required this.workspaceBlobs,
    required this.workspaceEntries,
    required this.projectVaultPaths,
    required this.agentPaths,
    required this.statistics,
    required this.media,
    required this.mediaPromises,
  });

  final List<_SnapshotAttachment> attachments;
  final Map<String, BackupBlob> workspaceBlobs;
  final Map<String, BackupWorkspaceEntry> workspaceEntries;
  final List<String> projectVaultPaths;
  final Map<String, String> agentPaths;
  final _BackupSnapshotStatistics statistics;
  final Map<String, BackupBlob> media;
  final List<HermesMediaBackupEntry> mediaPromises;
}

final class _SnapshotAttachment {
  const _SnapshotAttachment({
    required this.id,
    required this.filePath,
    required this.fileSize,
  });

  final int id;
  final String filePath;
  final int fileSize;
}

final class _BackupSnapshotStatistics {
  const _BackupSnapshotStatistics({
    required this.foldersCount,
    required this.systemPromptsCount,
    required this.conversationsCount,
    required this.messagesCount,
  });

  final int foldersCount;
  final int systemPromptsCount;
  final int conversationsCount;
  final int messagesCount;

  BackupStatistics copyWithAttachmentData({
    required Map<String, BackupBlob> attachments,
    required Map<String, BackupBlob> projectVaultFiles,
  }) {
    return BackupStatistics(
      foldersCount: foldersCount,
      systemPromptsCount: systemPromptsCount,
      conversationsCount: conversationsCount,
      messagesCount: messagesCount,
      attachmentsCount: attachments.length,
      attachmentsSizeBytes: attachments.values.fold<int>(
        0,
        (total, bytes) => total + bytes.length,
      ),
      projectFilesCount: projectVaultFiles.length,
      projectFilesSizeBytes: projectVaultFiles.values.fold<int>(
        0,
        (total, bytes) => total + bytes.length,
      ),
    );
  }
}
