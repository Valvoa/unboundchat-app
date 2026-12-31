// SPDX-License-Identifier: MIT
part of 'attachment_sync_service.dart';

/// Remote blob maintenance operations for [AttachmentSyncService].
extension AttachmentSyncRemoteMaintenance on AttachmentSyncService {
  Future<Uint8List> _downloadBlob(
    String storagePath, {
    String? runId,
    int? expectedSize,
  }) async {
    _attachmentBlobFormat(storagePath, _ownedUserId());
    try {
      return await _readDownloadStore(
        _blobStore,
        storagePath,
        stage: 'primary_blob_download',
        expectedSize: expectedSize,
        runId: runId,
      );
    } on RemoteBlobStoreException catch (primary) {
      // Auth and transient faults affect the request, not object placement.
      // Only a missing or old unclassified object needs the migration fallback.
      if (primary.isRetriable ||
          primary.subtype == RemoteBlobStoreFailureSubtype.getAuth) {
        rethrow;
      }
      try {
        return await _readDownloadStore(
          _legacyBlobStore,
          storagePath,
          stage: 'legacy_blob_download',
          expectedSize: expectedSize,
          runId: runId,
        );
      } on RemoteBlobStoreException catch (legacy) {
        if (legacy.isRetriable ||
            legacy.subtype == RemoteBlobStoreFailureSubtype.getAuth) {
          rethrow;
        }
        // One missing store cannot prove that both stores lack the object.
        if (primary.subtype != RemoteBlobStoreFailureSubtype.getNotFound) {
          throw primary;
        }
        rethrow;
      }
    }
  }

  Future<Uint8List> _readDownloadStore(
    RemoteBlobStore store,
    String storagePath, {
    required String stage,
    int? expectedSize,
    String? runId,
  }) async {
    final owner = _ownedUserId();
    final elapsed = Stopwatch()..start();
    AppLogger.instance.event(
      syncAttachmentCheckpoint(SyncDiagnosticStatus.started),
      fields: syncCheckpointFields(
        stage: stage,
        status: SyncDiagnosticStatus.started,
        elapsed: elapsed.elapsed,
        total: 1,
      ),
      releaseVisible: true,
    );
    try {
      final bytes = await store.getObject(
        storagePath,
        expectedSize: expectedSize,
      );
      _verifyOwner(owner);
      AppLogger.instance.event(
        syncAttachmentCheckpoint(SyncDiagnosticStatus.completed),
        fields: syncCheckpointFields(
          stage: stage,
          status: SyncDiagnosticStatus.completed,
          elapsed: elapsed.elapsed,
          completed: 1,
          total: 1,
        ),
        releaseVisible: true,
      );
      return bytes;
    } catch (error) {
      if (error is SyncOwnershipException) rethrow;
      final failure = RemoteBlobStoreException.fromDownloadError(error);
      AppLogger.instance.event(
        (failure.subtype == RemoteBlobStoreFailureSubtype.getTimeout ||
                failure.subtype == RemoteBlobStoreFailureSubtype.signTimeout)
            ? LogEvents.syncAttachmentDownloadTimedOut
            : LogEvents.syncAttachmentDownloadDegraded,
        fields: {
          'stage': LogValue.token('download'),
          'syncPhase': LogValue.token('attachment_download'),
          'blobAction': LogValue.name(
            failure.action == RemoteBlobAction.unknown
                ? RemoteBlobAction.get
                : failure.action,
          ),
          'store': LogValue.token(stage),
          'errorCode': LogValue.errorCode(failure.errorCode),
          if (failure.httpStatus != null)
            'httpStatus': LogValue.count(failure.httpStatus!),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: failure,
        releaseVisible: true,
      );
      throw failure;
    }
  }

  Future<void> _deleteBlobs(List<String> storagePaths, {String? runId}) async {
    if (storagePaths.isEmpty) return;
    final ownerId = _ownedUserId();

    Object? firstError;
    var availableStores = 0;
    final stores = <({RemoteBlobStore store, String stage})>[
      (store: _blobStore, stage: 'primary_blob_delete'),
      if (!identical(_blobStore, _legacyBlobStore))
        (store: _legacyBlobStore, stage: 'legacy_blob_delete'),
    ];
    for (final entry in stores) {
      final elapsed = Stopwatch()..start();
      AppLogger.instance.event(
        syncAttachmentCheckpoint(SyncDiagnosticStatus.started),
        fields: syncCheckpointFields(
          stage: entry.stage,
          status: SyncDiagnosticStatus.started,
          elapsed: elapsed.elapsed,
          total: storagePaths.length,
        ),
        releaseVisible: true,
      );
      try {
        if (!await entry.store.ensureAvailable()) {
          _verifyOwner(ownerId);
          AppLogger.instance.event(
            syncAttachmentCheckpoint(SyncDiagnosticStatus.observed),
            fields: syncCheckpointFields(
              stage: entry.stage,
              status: SyncDiagnosticStatus.observed,
              elapsed: elapsed.elapsed,
              total: storagePaths.length,
            ),
            releaseVisible: true,
          );
          continue;
        }
        _verifyOwner(ownerId);
        availableStores++;
        await entry.store.deleteObjects(storagePaths);
        _verifyOwner(ownerId);
        AppLogger.instance.event(
          syncAttachmentCheckpoint(SyncDiagnosticStatus.completed),
          fields: syncCheckpointFields(
            stage: entry.stage,
            status: SyncDiagnosticStatus.completed,
            elapsed: elapsed.elapsed,
            completed: storagePaths.length,
            total: storagePaths.length,
          ),
          releaseVisible: true,
        );
      } catch (e) {
        if (e is SyncOwnershipException) rethrow;
        firstError ??= e;
        AppLogger.instance.event(
          syncAttachmentCheckpoint(SyncDiagnosticStatus.failed),
          fields: syncCheckpointFields(
            stage: entry.stage,
            status: SyncDiagnosticStatus.failed,
            elapsed: elapsed.elapsed,
            completed: storagePaths.length,
            total: storagePaths.length,
            failed: storagePaths.length,
            error: e,
          ),
          releaseVisible: true,
        );
        AppLogger.instance.event(
          LogEvents.syncAttachmentCycleDegraded,
          fields: {
            'step': LogValue.token('blob_delete'),
            'count': LogValue.count(storagePaths.length),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
          error: e,
        );
      }
    }

    if (firstError != null || availableStores == 0) {
      throw RemoteBlobStoreException(
        'Failed to delete attachment blobs',
        firstError,
      );
    }
  }

  Future<int> _finalizeTombstonedStoragePaths(
    List<Map<String, dynamic>> rows,
  ) async {
    if (rows.isEmpty) return 0;
    final result = await _boundedAttachmentWrite(
      () => _supabase.rpc(
        'finalize_own_attachment_blob_deletions',
        params: {
          'p_items': rows
              .map(
                (row) => {
                  'sync_id': row['sync_id'],
                  'revision': row['revision'],
                  'storage_path': row['storage_path'],
                },
              )
              .toList(growable: false),
        },
      ),
      operationName: 'tombstone_blob_finalization',
    );
    return (result as num).toInt();
  }

  Future<bool> _clearTombstonedStoragePath(
    String syncId,
    String storagePath,
    int expectedRevision,
  ) async {
    return await _finalizeTombstonedStoragePaths([
          {
            'sync_id': syncId,
            'storage_path': storagePath,
            'revision': expectedRevision,
          },
        ]) ==
        1;
  }

  Future<void> _deleteTombstonedAttachmentBlob({
    required String syncId,
    required String? storagePath,
    required int revision,
    String? runId,
  }) async {
    if (storagePath == null || storagePath.isEmpty) return;
    await _deleteBlobs([storagePath], runId: runId);
    if (!await _clearTombstonedStoragePath(syncId, storagePath, revision)) {
      throw StateError('Attachment changed while finalizing blob deletion');
    }
  }

  /// Deletes blobs left discoverable on tombstoned metadata rows, then clears
  /// each path with a revision-checked update. A failed blob operation leaves
  /// the path intact so the next maintenance pass can retry it.
  Future<int> _drainTombstonedAttachmentBlobs({String? runId}) async {
    final ownerId = _ownedUserId();
    final rows = await SyncRemotePager.fetchAll(
      buildQuery: () => _supabase
          .from('sync_attachments')
          .select('sync_id, storage_path, revision, updated_at')
          .eq('user_id', ownerId)
          .eq('is_deleted', true),
      boundPage: _boundAttachmentPage('tombstone_inventory'),
    );
    _verifyOwner(ownerId);
    final pending = (rows as List)
        .where(
          (row) =>
              row['storage_path'] is String &&
              (row['storage_path'] as String).isNotEmpty,
        )
        .map((row) => Map<String, dynamic>.from(row as Map))
        .toList(growable: false);
    if (pending.isEmpty) return 0;
    await AttachmentSyncOperation.requireSyncOn();

    final elapsed = Stopwatch()..start();
    AppLogger.instance.event(
      syncAttachmentCheckpoint(SyncDiagnosticStatus.started),
      fields: syncCheckpointFields(
        stage: 'tombstone_cleanup',
        status: SyncDiagnosticStatus.started,
        elapsed: elapsed.elapsed,
        total: pending.length,
      ),
      releaseVisible: true,
    );
    var cleared = 0;
    try {
      await _deleteBlobs(
        pending.map((row) => row['storage_path'] as String).toSet().toList(),
        runId: runId,
      );
      _verifyOwner(ownerId);
      const finalizeBatchSize = 200;
      for (
        var offset = 0;
        offset < pending.length;
        offset += finalizeBatchSize
      ) {
        final candidateEnd = offset + finalizeBatchSize;
        final end = candidateEnd < pending.length
            ? candidateEnd
            : pending.length;
        final batch = pending.sublist(offset, end);
        _verifyOwner(ownerId);
        final batchCleared = await _finalizeTombstonedStoragePaths(batch);
        cleared += batchCleared;
        if (batchCleared != batch.length) {
          throw StateError('Attachment changed while finalizing blob deletion');
        }
      }
      AppLogger.instance.event(
        syncAttachmentCheckpoint(SyncDiagnosticStatus.completed),
        fields: syncCheckpointFields(
          stage: 'tombstone_cleanup',
          status: SyncDiagnosticStatus.completed,
          elapsed: elapsed.elapsed,
          completed: cleared,
          total: pending.length,
        ),
        releaseVisible: true,
      );
      return cleared;
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (error) {
      if (error is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        syncAttachmentCheckpoint(SyncDiagnosticStatus.failed),
        fields: syncCheckpointFields(
          stage: 'tombstone_cleanup',
          status: SyncDiagnosticStatus.failed,
          elapsed: elapsed.elapsed,
          completed: cleared,
          total: pending.length,
          failed: pending.length - cleared,
          error: error,
        ),
        releaseVisible: true,
      );
      rethrow;
    }
  }

  /// Delete synced attachment from remote storage
  Future<void> deleteRemoteAttachment(String syncId, {String? runId}) async {
    final ownerId = _ownedUserId();
    if (!_auth.isAuthenticated) return;

    try {
      final result = await _boundedAttachmentRead(
        () => _supabase
            .from('sync_attachments')
            .select('storage_path,revision,is_deleted')
            .eq('user_id', ownerId)
            .eq('sync_id', syncId)
            .maybeSingle(),
        operationName: 'delete_inventory',
      );
      if (result == null) return;
      _verifyOwner(ownerId);

      var revision = result['revision'] as int;
      if (result['is_deleted'] != true) {
        final tombstoned = await _tombstoneRemoteAttachment(syncId, revision);
        if (!tombstoned) {
          throw StateError(
            'Remote attachment changed during delete '
            '${SyncLog.syncRef(syncId)}',
          );
        }
        revision++;
      }

      await _deleteTombstonedAttachmentBlob(
        syncId: syncId,
        storagePath: result['storage_path'] as String?,
        revision: revision,
        runId: runId,
      );

      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleTrace,
        fields: {
          'step': LogValue.token('remote_deleted'),
          'syncRef': LogValue.ref(LogRef.uuid(syncId)),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncAttachmentDeleteFailed,
        fields: {
          'syncRef': LogValue.ref(LogRef.uuid(syncId)),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: SyncLog.unwrapCause(e),
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Get storage usage for synced attachments
  Future<int> getStorageUsage() async {
    final ownerId = _ownedUserId();
    if (!_auth.isAuthenticated) return 0;

    try {
      // This is a simplified calculation - for accurate usage,
      // you'd need to query Supabase storage API
      final result = await SyncRemotePager.fetchAll(
        buildQuery: () => _supabase
            .from('sync_attachments')
            .select('sync_id, updated_at')
            .eq('user_id', ownerId)
            .eq('is_deleted', false),
        boundPage: _boundAttachmentPage('storage_usage_inventory'),
      );
      _verifyOwner(ownerId);

      // Estimate based on count (actual implementation would sum file sizes)
      return (result as List).length;
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleDegraded,
        fields: {'step': LogValue.token('storage_usage')},
        error: e,
      );
      return 0;
    }
  }

  /// Delete ALL remote attachments for the current user
  /// Called when attachment sync is disabled to free up storage
  /// Messages remain synced - only attachment files are removed
  Future<DeleteAllAttachmentsResult> deleteAllRemoteAttachments() async {
    var deleted = false;
    _uploadsHeld = true;
    try {
      final result = await _deleteAllRemoteAttachments();
      deleted = result.success;
      return result;
    } finally {
      _uploadsHeld = deleted;
    }
  }

  Future<DeleteAllAttachmentsResult> _deleteAllRemoteAttachments() async {
    final ownerId = _ownedUserId();
    if (!_auth.isAuthenticated) {
      return DeleteAllAttachmentsResult(
        success: false,
        error: 'Not authenticated',
      );
    }

    try {
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleStarted,
        fields: {'step': LogValue.token('remote_delete_all')},
      );

      // A file already being sent must land first, or it outlives this.
      await _uploadUnderWay
          // log-hygiene: ignore The upload phase reports its own failure or cancellation.
          ?.onError<Object>((_, _) {})
          .timeout(_timeouts.cycle);

      // Enumerate immutable row identities and revisions before mutating. Each
      // tombstone is conditional on that revision, so a concurrent update is
      // preserved rather than having its blob deleted underneath it.
      final attachments = await SyncRemotePager.fetchAll(
        buildQuery: () => _supabase
            .from('sync_attachments')
            .select('sync_id, storage_path, revision, updated_at')
            .eq('user_id', ownerId)
            .eq('is_deleted', false),
        boundPage: _boundAttachmentPage('delete_all_inventory'),
      );
      _verifyOwner(ownerId);

      final attachmentList = attachments as List;
      final firstRevisionBySyncId = <String, int>{};
      for (final attachment in attachmentList) {
        firstRevisionBySyncId.putIfAbsent(
          attachment['sync_id'] as String,
          () => attachment['revision'] as int,
        );
      }
      var deletedCount = 0;
      var conflictCount = 0;
      for (final entry in firstRevisionBySyncId.entries) {
        _verifyOwner(ownerId);
        final tombstoned = await _tombstoneRemoteAttachment(
          entry.key,
          entry.value,
        );
        if (!tombstoned) {
          conflictCount++;
          continue;
        }
        deletedCount++;
      }

      final deletedBlobCount = await _drainTombstonedAttachmentBlobs();
      if (deletedBlobCount > 0) {
        AppLogger.instance.event(
          LogEvents.syncAttachmentSyncObserved,
          fields: {
            'step': LogValue.token('remote_blobs_deleted'),
            'count': LogValue.count(deletedBlobCount),
          },
        );
      }
      AppLogger.instance.event(
        LogEvents.syncAttachmentSyncObserved,
        fields: {
          'step': LogValue.token('remote_delete_all'),
          'count': LogValue.count(deletedCount),
        },
      );

      if (conflictCount > 0) {
        return DeleteAllAttachmentsResult(
          success: false,
          deletedCount: deletedCount,
          error: '$conflictCount attachments changed during deletion',
        );
      }
      return DeleteAllAttachmentsResult(
        success: true,
        deletedCount: deletedCount,
      );
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (e, stackTrace) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncAttachmentSyncFailed,
        fields: {'stage': LogValue.token('remote_delete_all')},
        error: SyncLog.unwrapCause(e),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return DeleteAllAttachmentsResult(
        success: false,
        error: SyncLog.errorSummary(e),
      );
    }
  }

  /// Find orphaned attachments (parent message or conversation deleted/missing)
  /// These are cloud attachments whose parent chain is broken
  Future<List<OrphanedAttachment>> findOrphanedAttachments({
    int limit = 50,
    String? runId,
  }) async {
    final ownerId = _ownedUserId();
    if (!_auth.isAuthenticated) return [];

    try {
      // Enumerate every parent set before classifying any attachment. A failed
      // page throws and the cleanup caller returns failure without mutations.
      final cloudAttachments = await SyncRemotePager.fetchAll(
        buildQuery: () => _supabase
            .from('sync_attachments')
            .select(
              'sync_id, storage_path, message_sync_id, revision, updated_at',
            )
            .eq('user_id', ownerId)
            .eq('is_deleted', false),
        boundPage: _boundAttachmentPage('orphan_attachment_inventory'),
      );
      _verifyOwner(ownerId);
      final activeMessages = await SyncRemotePager.fetchAll(
        buildQuery: () => _supabase
            .from('sync_messages')
            .select('sync_id, conversation_sync_id, updated_at')
            .eq('user_id', ownerId)
            .eq('is_deleted', false),
        boundPage: _boundAttachmentPage('orphan_message_inventory'),
      );
      _verifyOwner(ownerId);
      final activeConversations = await SyncRemotePager.fetchAll(
        buildQuery: () => _supabase
            .from('sync_conversations')
            .select('sync_id, updated_at')
            .eq('user_id', ownerId)
            .eq('is_deleted', false),
        boundPage: _boundAttachmentPage('orphan_conversation_inventory'),
      );
      _verifyOwner(ownerId);

      final activeConvSyncIds = (activeConversations as List)
          .map((c) => c['sync_id'] as String)
          .toSet();

      // Build set of truly active messages (message active AND conversation active)
      // Also track messages with null conversation_sync_id
      final trulyActiveMessageSyncIds = <String>{};
      final messagesWithDeletedConv =
          <String, String>{}; // msgSyncId -> convSyncId
      int nullConvCount = 0;

      for (final msg in activeMessages as List) {
        final msgSyncId = msg['sync_id'] as String;
        final convSyncId = msg['conversation_sync_id'] as String?;

        if (convSyncId == null) {
          // Message has no conversation_sync_id
          trulyActiveMessageSyncIds.add(msgSyncId);
          nullConvCount++;
        } else if (activeConvSyncIds.contains(convSyncId)) {
          // Message's conversation is active - message is truly active
          trulyActiveMessageSyncIds.add(msgSyncId);
        } else {
          // Message's conversation is deleted/missing - this is a CASCADE DELETE BUG!
          // The message should have been marked is_deleted=true when conv was deleted
          messagesWithDeletedConv[msgSyncId] = convSyncId;
        }
      }

      // Log cascade delete issues (messages with deleted parent conversations)
      if (messagesWithDeletedConv.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.syncLocalOrphanCleanupDegraded,
          fields: {
            'step': LogValue.token('cascade_gap'),
            'count': LogValue.count(messagesWithDeletedConv.length),
          },
        );
        // Log first few for debugging
        var count = 0;
        for (final entry in messagesWithDeletedConv.entries) {
          if (count++ >= 5) break;
          AppLogger.instance.event(
            LogEvents.syncLocalOrphanCleanupDegraded,
            fields: {
              'step': LogValue.token('orphan_message'),
              'syncRef': LogValue.ref(LogRef.uuid(entry.key)),
              'parentRef': LogValue.ref(LogRef.uuid(entry.value)),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
            },
          );
        }
      }

      // Debug logging for orphan detection
      AppLogger.instance.event(
        LogEvents.syncAttachmentOrphanCleanupTrace,
        fields: {
          'step': LogValue.token('inventory'),
          'cloudCount': LogValue.count((cloudAttachments as List).length),
          'messageCount': LogValue.count((activeMessages as List).length),
          'activeMessageCount': LogValue.count(
            trulyActiveMessageSyncIds.length,
          ),
          'conversationCount': LogValue.count(activeConvSyncIds.length),
          'nullParentCount': LogValue.count(nullConvCount),
          'deletedParentCount': LogValue.count(messagesWithDeletedConv.length),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );

      // Find attachments whose parent chain is broken
      final orphans = <OrphanedAttachment>[];
      for (final att in cloudAttachments as List) {
        final messageSyncId = att['message_sync_id'] as String?;
        if (messageSyncId == null ||
            !trulyActiveMessageSyncIds.contains(messageSyncId)) {
          // Determine the reason for orphan status
          String reason;
          if (messageSyncId == null) {
            reason = 'null message_sync_id';
          } else if (messagesWithDeletedConv.containsKey(messageSyncId)) {
            reason = 'parent conversation deleted/missing';
          } else {
            reason = 'message does not exist or is deleted';
          }

          orphans.add(
            OrphanedAttachment(
              syncId: att['sync_id'] as String,
              storagePath: att['storage_path'] as String?,
              messageSyncId: messageSyncId,
              revision: att['revision'] as int,
            ),
          );

          // Log first few orphan reasons for debugging
          if (orphans.length <= 5) {
            AppLogger.instance.event(
              LogEvents.syncAttachmentOrphanCleanupTrace,
              fields: {
                'step': LogValue.token('orphan_found'),
                'syncRef': LogValue.ref(LogRef.uuid(att['sync_id'])),
                'reason': LogValue.token(reason),
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
              },
            );
          }

          if (orphans.length >= limit) break;
        }
      }

      if (orphans.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.syncAttachmentSyncObserved,
          fields: {
            'step': LogValue.token('orphans_found'),
            'count': LogValue.count(orphans.length),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
        );
      }

      return orphans;
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (e, stackTrace) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncLocalOrphanCleanupFailed,
        fields: {
          'step': LogValue.token('inventory'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: SyncLog.unwrapCause(e),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Clean up orphaned attachments (delete storage + mark as deleted)
  /// Call this periodically during sync (e.g., once per 24 hours)
  Future<OrphanCleanupResult> cleanupOrphanedAttachments({
    int batchSize = 10,
    String? runId,
  }) async {
    final ownerId = _ownedUserId();
    if (!_auth.isAuthenticated) {
      return OrphanCleanupResult(success: false, error: 'Not authenticated');
    }

    try {
      // Finish any blob deletion that committed its tombstone on a prior run
      // before creating more cleanup work.
      await _drainTombstonedAttachmentBlobs(runId: runId);
      _verifyOwner(ownerId);
      final orphans = await findOrphanedAttachments(
        limit: batchSize,
        runId: runId,
      );
      _verifyOwner(ownerId);
      if (orphans.isEmpty) {
        return OrphanCleanupResult(
          success: true,
          foundCount: 0,
          cleanedCount: 0,
        );
      }

      var cleaned = 0;
      var conflictCount = 0;
      for (final orphan in orphans) {
        _verifyOwner(ownerId);
        try {
          final tombstoned = await _tombstoneRemoteAttachment(
            orphan.syncId,
            orphan.revision,
          );
          if (!tombstoned) {
            conflictCount++;
            continue;
          }
          cleaned++;
        } on BoundedRemoteTimeout {
          // The tombstone may have committed. Do not continue with more writes
          // or drain blobs during this pass; later maintenance will reconcile.
          rethrow;
        } catch (e) {
          if (e is SyncOwnershipException) rethrow;
          conflictCount++;
          AppLogger.instance.event(
            LogEvents.syncAttachmentOrphanCleanupDegraded,
            fields: {
              'step': LogValue.token('tombstone'),
              'syncRef': LogValue.ref(LogRef.uuid(orphan.syncId)),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
            },
            error: e,
          );
        }
      }

      String? blobError;
      try {
        final deletedBlobCount = await _drainTombstonedAttachmentBlobs(
          runId: runId,
        );
        if (deletedBlobCount > 0) {
          AppLogger.instance.event(
            LogEvents.syncAttachmentOrphanCleanupTrace,
            fields: {
              'step': LogValue.token('blobs_deleted'),
              'count': LogValue.count(deletedBlobCount),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
            },
          );
        }
      } on BoundedRemoteTimeout {
        rethrow;
      } catch (e) {
        if (e is SyncOwnershipException) rethrow;
        blobError = SyncLog.errorSummary(e);
        AppLogger.instance.event(
          LogEvents.syncAttachmentOrphanCleanupDegraded,
          fields: {
            'step': LogValue.token('blob_delete'),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
          error: e,
        );
      }

      AppLogger.instance.event(
        LogEvents.syncAttachmentSyncObserved,
        fields: {
          'step': LogValue.token('orphans_cleaned'),
          'count': LogValue.count(cleaned),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );

      final errors = <String>[
        if (conflictCount > 0)
          '$conflictCount attachments changed during cleanup',
        if (blobError != null) 'Blob cleanup failed: $blobError',
      ];
      return OrphanCleanupResult(
        success: errors.isEmpty,
        foundCount: orphans.length,
        cleanedCount: cleaned,
        error: errors.isEmpty ? null : errors.join('; '),
      );
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (e, stackTrace) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncLocalOrphanCleanupFailed,
        fields: {
          'step': LogValue.token('cleanup'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: SyncLog.unwrapCause(e),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return OrphanCleanupResult(
        success: false,
        error: SyncLog.errorSummary(e),
      );
    }
  }

  /// Retry downloading attachments whose parent messages now exist locally
  ///
  /// This handles the race condition where attachments sync before their parent
  /// messages. Once the parent message arrives, we can link the attachment.
  /// Returns the count of successfully retried attachments.
  Future<int> retryOrphanedAttachments({String? runId}) async {
    final ownerId = _ownedUserId();
    if (!_auth.isAuthenticated || !_encryption.isInitialized) return 0;

    int retried = 0;

    try {
      // Get remote attachments that we might not have locally
      final remoteAttachments = await SyncRemotePager.fetchAll(
        buildQuery: () => _supabase
            .from('sync_attachments')
            .select()
            .eq('user_id', ownerId)
            .eq('is_deleted', false),
        boundPage: _boundAttachmentPage('orphan_retry_inventory'),
      );

      _verifyOwner(ownerId);
      final localAttachments = await _db.select(_db.attachments).get();
      _verifyOwner(ownerId);
      final localMessages = await _db.select(_db.messages).get();
      _verifyOwner(ownerId);
      final localAttachmentSyncIds = localAttachments
          .map((attachment) => attachment.syncId)
          .whereType<String>()
          .toSet();
      final localMessageSyncIds = localMessages
          .map((message) => message.syncId)
          .whereType<String>()
          .toSet();

      for (final remote in remoteAttachments) {
        _verifyOwner(ownerId);
        final syncId = remote['sync_id'] as String;
        final messageSyncId = remote['message_sync_id'] as String?;

        if (messageSyncId == null) continue;

        // Check if we already have this attachment locally
        if (localAttachmentSyncIds.contains(syncId)) continue;

        // Check if parent message now exists locally
        if (localMessageSyncIds.contains(messageSyncId)) {
          // Parent exists now - try to download
          try {
            if (await _downloadIsHeld(remote) || await _downloadAuthIsHeld()) {
              continue;
            }
            await _downloadAttachment(remote, runId: runId);
            await _clearDownloadRetry(remote);
            _verifyOwner(ownerId);
            retried++;
            AppLogger.instance.event(
              LogEvents.syncAttachmentOrphanCleanupTrace,
              fields: {
                'step': LogValue.token('retry_item'),
                'syncRef': LogValue.ref(LogRef.uuid(syncId)),
                'parentRef': LogValue.ref(LogRef.uuid(messageSyncId)),
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
              },
            );
          } catch (e) {
            if (e is SyncOwnershipException) rethrow;
            await _recordDownloadFailure(remote, e, runId: runId);
          }
        }
      }

      if (retried > 0) {
        AppLogger.instance.event(
          LogEvents.syncAttachmentOrphanRetryObserved,
          fields: {
            'count': LogValue.count(retried),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
        );
      }
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncAttachmentOrphanCleanupDegraded,
        fields: {
          'step': LogValue.token('retry_batch'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: e,
      );
    }

    return retried;
  }

  /// Increment sync_version on server after successful upload
  /// This notifies other devices that new attachments are available
  Future<void> _incrementSyncVersion({String? runId}) async {
    await AttachmentSyncOperation.requireSyncOn();
    final userId = _ownedUserId();
    final requestId = _uuid.v4();

    try {
      // Call RPC function for atomic increment
      await _boundedAttachmentWrite(
        () => _supabase.rpc(
          'increment_sync_version',
          params: {'p_user_id': userId, 'p_request_id': requestId},
        ),
        operationName: 'version_increment_rpc',
      );
      AppLogger.instance.event(
        LogEvents.syncVersionTrace,
        fields: {
          'step': LogValue.token('attachment_rpc_increment'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );
      // log-hygiene: ignore boundedRemote emitted the one line for this outcome
    } on BoundedRemoteTimeout {
      // The non-idempotent increment may already have landed. Falling back
      // could increment a second time, so defer notification to a later cycle.
      return;
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      // If RPC doesn't exist, fallback to manual increment
      AppLogger.instance.event(
        LogEvents.syncVersionDegraded,
        fields: {
          'step': LogValue.token('attachment_rpc_fallback'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: e,
      );
      try {
        // Get current version first
        final profile = await _boundedAttachmentRead(
          () => _supabase
              .from('user_sync_profiles')
              .select('sync_version')
              .eq('id', userId)
              .maybeSingle(),
          operationName: 'version_fallback_read',
        );
        final currentVersion = (profile?['sync_version'] as int?) ?? 0;

        _verifyOwner(userId);
        await _boundedAttachmentWrite(
          () => _supabase
              .from('user_sync_profiles')
              .update({
                'sync_version': currentVersion + 1,
                'updated_at': DateTime.now().toIso8601String(),
              })
              .eq('id', userId),
          operationName: 'version_fallback_write',
        );
        AppLogger.instance.event(
          LogEvents.syncVersionTrace,
          fields: {
            'step': LogValue.token('attachment_manual_increment'),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
        );
        // log-hygiene: ignore boundedRemote emitted the one line for this outcome
      } on BoundedRemoteTimeout {
        // A stalled read or write is unknown; do not attempt another write.
        return;
      } catch (e2) {
        if (e2 is SyncOwnershipException) rethrow;
        AppLogger.instance.event(
          LogEvents.syncVersionFailed,
          fields: {
            'step': LogValue.token('attachment_manual_increment'),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
          error: SyncLog.errorSummary(e2),
          localErrorDetail: true,
        );
      }
    }
  }
}
