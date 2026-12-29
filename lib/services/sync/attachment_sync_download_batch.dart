// SPDX-License-Identifier: MIT
part of 'attachment_sync_service.dart';

/// Inventory and progress for attachment downloads.
extension AttachmentSyncDownloadBatch on AttachmentSyncService {
  /// Download attachments that exist remotely but not locally
  ///
  /// Uses the syncId column in the attachments table to track which
  /// attachments have already been downloaded, preventing duplicates.
  /// Returns accurate counts - only actually downloaded/processed attachments
  /// are counted, not skipped orphans waiting for parent messages.
  ///
  /// If [onFetchMissingMessages] is set and attachments are skipped due to
  /// missing parent messages, this method will:
  /// 1. Collect the missing parent message sync IDs
  /// 2. Call the callback to fetch those messages
  /// 3. Retry downloading the skipped attachments
  Future<AttachmentSyncResult> _downloadMissingAttachments({
    void Function()? onProgress,
    String? runId,
  }) async {
    runId ??= SyncLog.newRunId();
    final ownerId = _ownedUserId();
    int downloaded = 0;
    int skipped = 0;
    int failed = 0;
    final evidence = _AttachmentFailureEvidence();
    void retainFailure(AttachmentDownloadFailure failure, StackTrace stack) {
      evidence.retain(failure, stack);
    }

    final elapsed = Stopwatch()..start();

    try {
      // Get remote attachments
      final remoteAttachments = await SyncRemotePager.fetchAll(
        buildQuery: () =>
            _supabase.from('sync_attachments').select().eq('user_id', ownerId),
        boundPage: _boundAttachmentPage('download_inventory'),
      );
      _verifyOwner(ownerId);

      await _pruneDownloadRetries(remoteAttachments as List);
      // Get attachments directory
      final attachmentsDir = await AppDirectories.getAttachmentsDirectory(
        identity: _db.localDataIdentity,
      );

      // Get list of existing local attachment files for efficient lookup
      final existingFiles = <String>{};
      if (await attachmentsDir.exists()) {
        await for (final entity in attachmentsDir.list()) {
          if (entity is File) {
            existingFiles.add(path.basename(entity.path));
          }
        }
      }
      _verifyOwner(ownerId);

      // Get all local attachments that have been synced (have syncId)
      final localAttachments = await _db.select(_db.attachments).get();

      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleTrace,
        fields: {
          'step': LogValue.token('download_scan'),
          'remoteCount': LogValue.count((remoteAttachments as List).length),
          'localCount': LogValue.count(localAttachments.length),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );

      // Build the set of syncIds whose bytes are actually complete. Merely
      // finding a path is insufficient: an interrupted legacy write may have
      // left a truncated file with a valid syncId prefix.
      final localAttachmentsBySyncId = UiWorkContext.measure(
        UiWorkKind.attachmentCycle,
        () => {
          for (final attachment in localAttachments)
            if (attachment.syncId != null) attachment.syncId!: attachment,
        },
      );
      final localSyncIds = <String>{};
      final preflightFailures = <String, AttachmentDownloadFailure>{};
      for (final remote in remoteAttachments) {
        _verifyOwner(ownerId);
        if (remote['is_deleted'] == true) continue;
        final syncId = remote['sync_id'] as String;
        final localAttachment = localAttachmentsBySyncId[syncId];
        try {
          if (localAttachment != null &&
              await _localFileMatchesEncryptedMetadata(
                remote,
                localAttachment.filePath,
              )) {
            localSyncIds.add(syncId);
            await _clearDownloadRetry(remote);
          }
        } catch (error) {
          AttachmentSyncOperation.requireCurrent();
          if (error is SyncOwnershipException) rethrow;
          preflightFailures[syncId] = AttachmentDownloadFailure.at(
            error,
            'decrypt',
          );
        }
      }
      final pendingRemoteAttachments = UiWorkContext.measure(
        UiWorkKind.attachmentCycle,
        () => (remoteAttachments as List)
            .where(
              (remote) =>
                  remote['is_deleted'] != true &&
                  !localSyncIds.contains(remote['sync_id']),
            )
            .toList(growable: false),
      );
      final retainedTombstoneCount = UiWorkContext.measure(
        UiWorkKind.attachmentCycle,
        () => remoteAttachments
            .where(
              (remote) =>
                  remote['is_deleted'] == true &&
                  remote['storage_path'] is String &&
                  (remote['storage_path'] as String).isNotEmpty,
            )
            .length,
      );
      AppLogger.instance.event(
        syncAttachmentCheckpoint(SyncDiagnosticStatus.observed),
        fields: syncCheckpointFields(
          stage: 'tombstone_inventory',
          status: SyncDiagnosticStatus.observed,
          elapsed: elapsed.elapsed,
          completed: retainedTombstoneCount,
          total: retainedTombstoneCount,
        ),
        releaseVisible: true,
      );
      AppLogger.instance.event(
        syncAttachmentCheckpoint(SyncDiagnosticStatus.started),
        fields: syncCheckpointFields(
          stage: 'download_batch',
          status: SyncDiagnosticStatus.started,
          elapsed: elapsed.elapsed,
          total: pendingRemoteAttachments.length,
        ),
        releaseVisible: true,
      );

      // Track skipped attachments for retry after fetching missing parents
      final skippedAttachments = <Map<String, dynamic>>[];
      final missingParentSyncIds = <String>{};
      var pendingOrdinal = 0;
      final quarantine = <SyncQuarantinedRow>[];

      for (final remote in remoteAttachments) {
        var tracksProgress = false;
        try {
          final syncId = remote['sync_id'] as String;
          if (remote['is_deleted'] == true) {
            // Blob deletion is scheduled maintenance. Performing it here used
            // to make the foreground download loop wait once per tombstone,
            // and this path could not clear storage_path after a successful
            // delete, so every subsequent sync repeated the same work.
            continue;
          }

          // Skip if we already have this attachment (by syncId)
          if (localSyncIds.contains(syncId)) {
            continue;
          }
          tracksProgress = true;
          final authHeld = await _downloadAuthIsHeld();
          if (await _downloadIsHeld(remote, authHeld: authHeld, runId: runId)) {
            final state = await _downloadRetry(remote);
            failed++;
            retainFailure(
              AttachmentDownloadFailure(
                state?['errorCode'] as String? ??
                    (authHeld
                        ? AppErrorCode.attachmentDownloadAuthRequired
                        : AppErrorCode.attachmentDownloadFailed),
                stage: state?['stage'] as String? ?? 'download',
              ),
              StackTrace.current,
            );
            quarantine.add(
              _quarantinedDownload(
                remote,
                code:
                    state?['errorCode'] as String? ??
                    (authHeld
                        ? AppErrorCode.attachmentDownloadAuthRequired
                        : null),
                stage: state?['stage'] as String?,
              ),
            );
            continue;
          }
          final preflightFailure = preflightFailures[syncId];
          if (preflightFailure != null) throw preflightFailure;
          AppLogger.instance.event(
            syncAttachmentCheckpoint(SyncDiagnosticStatus.started),
            fields: syncCheckpointFields(
              stage: 'download_item',
              status: SyncDiagnosticStatus.started,
              elapsed: elapsed.elapsed,
              completed: pendingOrdinal,
              total: pendingRemoteAttachments.length,
              failed: failed,
            ),
            releaseVisible: true,
          );

          // Check if file exists locally (from previous sync without DB record)
          final localFileName = await _findCompleteLocalFileName(
            remote,
            existingFiles,
            attachmentsDir,
          );

          bool wasProcessed;
          String? missingParentId;

          if (localFileName.isNotEmpty) {
            // File exists but no DB record - create record only
            final result = await _createAttachmentRecordOnlyWithParentCheck(
              remote,
              AttachmentStoragePath.withinDirectory(
                attachmentsDir.path,
                localFileName,
              ),
              runId: runId,
            );
            wasProcessed = result.wasProcessed;
            missingParentId = result.missingParentSyncId;
          } else {
            // Neither file nor DB record - download and create both
            final result = await _downloadAttachmentWithParentCheck(
              remote,
              runId: runId,
            );
            wasProcessed = result.wasProcessed;
            missingParentId = result.missingParentSyncId;
          }

          if (wasProcessed) {
            await _clearDownloadRetry(remote);
            downloaded++;
          } else if (missingParentId != null) {
            // Parent absence precedes any transfer. Keep the admitted recovery
            // available when the parent arrives, rather than spending it here.
            await _clearDownloadRetry(remote);
            // Track for retry after fetching missing parent
            skippedAttachments.add(remote);
            missingParentSyncIds.add(missingParentId);
            skipped++;
          }
          final itemStatus = missingParentId == null
              ? SyncDiagnosticStatus.completed
              : SyncDiagnosticStatus.observed;
          AppLogger.instance.event(
            syncAttachmentCheckpoint(itemStatus),
            fields: syncCheckpointFields(
              stage: 'download_item',
              status: itemStatus,
              elapsed: elapsed.elapsed,
              completed: pendingOrdinal + 1,
              total: pendingRemoteAttachments.length,
              failed: failed,
            ),
            releaseVisible: true,
          );
        } catch (error, stack) {
          AttachmentSyncOperation.requireCurrent();
          if (error is SyncOwnershipException) rethrow;
          failed++;
          final failure = AttachmentDownloadFailure.at(error, 'db');
          retainFailure(failure, stack);
          await _recordDownloadFailure(remote, error, runId: runId);
          quarantine.add(
            _quarantinedDownload(
              remote,
              code: failure.errorCode,
              stage: failure.stage,
            ),
          );
        } finally {
          if (tracksProgress) {
            pendingOrdinal++;
            // Every item in the initial pending count terminates exactly once,
            // even when it remains pending for a later retry.
            onProgress?.call();
          }
        }
      }

      // If we have missing parents and a callback to fetch them, retry
      if (missingParentSyncIds.isNotEmpty && onFetchMissingMessages != null) {
        AppLogger.instance.event(
          LogEvents.syncAttachmentParentBatchObserved,
          fields: {
            'step': LogValue.token('fetch_missing'),
            'parentCount': LogValue.count(missingParentSyncIds.length),
            'attachmentCount': LogValue.count(skippedAttachments.length),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
        );

        try {
          await onFetchMissingMessages!(missingParentSyncIds);
          _verifyOwner(ownerId);

          // Retry skipped attachments after fetching parents
          int retriedCount = 0;
          for (final remote in skippedAttachments) {
            _verifyOwner(ownerId);
            try {
              if (await _downloadIsHeld(remote, runId: runId)) {
                continue;
              }
              final localFileName = await _findCompleteLocalFileName(
                remote,
                existingFiles,
                attachmentsDir,
              );

              bool wasProcessed;
              if (localFileName.isNotEmpty) {
                wasProcessed = await _createAttachmentRecordOnly(
                  remote,
                  AttachmentStoragePath.withinDirectory(
                    attachmentsDir.path,
                    localFileName,
                  ),
                  runId: runId,
                );
              } else {
                wasProcessed = await _downloadAttachment(remote, runId: runId);
              }

              if (wasProcessed) {
                await _clearDownloadRetry(remote);
                retriedCount++;
                downloaded++;
                skipped--;
              }
            } catch (e, stack) {
              AttachmentSyncOperation.requireCurrent();
              if (e is SyncOwnershipException) rethrow;
              skipped--;
              failed++;
              final failure = AttachmentDownloadFailure.at(e, 'db');
              retainFailure(failure, stack);
              await _recordDownloadFailure(remote, e, runId: runId);
              quarantine.add(
                _quarantinedDownload(
                  remote,
                  code: failure.errorCode,
                  stage: failure.stage,
                ),
              );
            }
          }

          if (retriedCount > 0) {
            AppLogger.instance.event(
              LogEvents.syncAttachmentParentBatchObserved,
              fields: {
                'step': LogValue.token('retry_completed'),
                'count': LogValue.count(retriedCount),
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
              },
            );
          }
        } catch (e) {
          AttachmentSyncOperation.requireCurrent();
          if (e is SyncOwnershipException) rethrow;
          AppLogger.instance.event(
            LogEvents.syncAttachmentParentBatchDegraded,
            fields: {
              'step': LogValue.token('fetch_missing'),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
            },
            error: e,
          );
        }
      } else if (skipped > 0) {
        AppLogger.instance.event(
          LogEvents.syncAttachmentParentBatchTrace,
          fields: {
            'step': LogValue.token('parents_not_synced'),
            'count': LogValue.count(skipped),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
        );
      }

      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleTrace,
        fields: {
          'step': LogValue.token('download_completed'),
          'downloaded': LogValue.count(downloaded),
          'skipped': LogValue.count(skipped),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );
      for (final remote in skippedAttachments) {
        if (!quarantine.any(
          (row) => row.syncRef == SyncLog.ref(remote['sync_id']),
        )) {
          final local =
              await (_db.select(
                    _db.attachments,
                  )..where((t) => t.syncId.equals(remote['sync_id'] as String)))
                  .getSingleOrNull();
          if (local == null) quarantine.add(_quarantinedDownload(remote));
        }
      }
      _downloadQuarantine = List.unmodifiable(quarantine);
      final unresolved = failed + skipped;
      final downloadStatus = unresolved == 0
          ? SyncDiagnosticStatus.completed
          : SyncDiagnosticStatus.observed;
      AppLogger.instance.event(
        syncAttachmentCheckpoint(downloadStatus),
        fields: syncCheckpointFields(
          stage: 'download_batch',
          status: downloadStatus,
          elapsed: elapsed.elapsed,
          completed: pendingRemoteAttachments.length,
          total: pendingRemoteAttachments.length,
          failed: unresolved,
        ),
        releaseVisible: true,
      );
      if (unresolved > 0) {
        return AttachmentSyncResult.failure(
          'Attachment downloads incomplete',
          cause: evidence.cause,
          causeStackTrace: evidence.stack,
          downloadPhaseCompleted: true,
          downloadedCount: downloaded,
          failedCount: unresolved,
          degraded: true,
        );
      }
      return AttachmentSyncResult.success(
        downloadedCount: downloaded,
        downloadPhaseCompleted: true,
      );
    } on BoundedRemoteTimeout catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncPullTimedOut,
        fields: {
          'entity': LogValue.token('attachment_inventory'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: e,
      );
      evidence.retain(e, stackTrace);
      return AttachmentSyncResult.failure(
        SyncLog.errorSummary(e),
        cause: evidence.cause,
        causeStackTrace: evidence.stack,
        downloadedCount: downloaded,
        failedCount: failed == 0 ? 1 : failed,
      );
    } catch (e, stackTrace) {
      AttachmentSyncOperation.requireCurrent();
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncPullDegraded,
        fields: {
          'entity': LogValue.token('attachment'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: e,
      );
      evidence.retain(e, stackTrace);
      return AttachmentSyncResult.failure(
        SyncLog.errorSummary(e),
        downloadedCount: downloaded,
        failedCount: failed == 0 ? 1 : failed,
        cause: evidence.cause,
        causeStackTrace: evidence.stack,
      );
    }
  }

  /// Result of downloading an attachment with parent check
  /// Contains whether it was processed and the missing parent sync ID if any
  ({bool wasProcessed, String? missingParentSyncId}) _makeDownloadResult(
    bool wasProcessed, [
    String? missingParentSyncId,
  ]) {
    return (
      wasProcessed: wasProcessed,
      missingParentSyncId: missingParentSyncId,
    );
  }
}
