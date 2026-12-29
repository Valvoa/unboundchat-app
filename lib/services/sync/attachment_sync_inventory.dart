// SPDX-License-Identifier: MIT
part of 'attachment_sync_service.dart';

/// Reads local parent admission and estimates pending attachment transfers.
extension AttachmentSyncInventory on AttachmentSyncService {
  Expression<bool> get _acknowledgedAttachmentParent =>
      _db.messages.syncId.isNotNull() &
      _db.messages.isDeleted.equals(false) &
      (_db.messages.pendingSync.equals(false) |
          _db.messages.syncedAt.isNotNull());

  /// Repair pre-upgrade acknowledgements outside the ordinary pull window.
  /// The cursor rotates so permanently absent parents cannot starve later rows.
  Future<void> _reconcileHeldParents({required String? runId}) async {
    if (_heldParentProbeAfter case final after? when _now().isBefore(after)) {
      return;
    }
    final owner = _ownedUserId();
    final parentIds = _db.selectOnly(_db.attachments)
      ..addColumns([_db.attachments.messageId]);
    final query = _db.select(_db.messages)
      ..where(
        (t) =>
            t.id.isBiggerThanValue(_heldParentProbeCursor) &
            t.id.isInQuery(parentIds) &
            t.isDeleted.equals(false) &
            t.pendingSync.equals(true) &
            t.syncedAt.isNull() &
            t.syncId.isNotNull(),
      )
      ..orderBy([(t) => OrderingTerm.asc(t.id)])
      ..limit(AttachmentSyncService.heldParentProbeLimit);
    final parents = await query.get();
    _verifyOwner(owner);
    if (parents.isEmpty) {
      _heldParentProbeCursor = 0;
      return;
    }
    _heldParentProbeCursor = parents.last.id;
    // Set before awaiting the request, including refused/unknown outcomes.
    _heldParentProbeAfter = _now().add(
      AttachmentSyncService.heldParentProbeBackoff,
    );
    AppLogger.instance.event(
      LogEvents.syncAttachmentCycleTrace,
      fields: {
        'step': LogValue.token('held_parent_reconcile_started'),
        'count': LogValue.count(parents.length),
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
      },
      releaseVisible: true,
    );
    final remote = await _boundedAttachmentRead(
      () => _supabase
          .from('sync_messages')
          .select(
            'user_id, sync_id, conversation_sync_id, is_deleted, updated_at',
          )
          .eq('user_id', owner)
          .inFilter('sync_id', parents.map((p) => p.syncId!).toList())
          .limit(AttachmentSyncService.heldParentProbeLimit),
      operationName: 'held_parent_reconcile',
    );
    _verifyOwner(owner);
    var repaired = 0;
    for (final parent in parents) {
      final conversation = await (_db.select(
        _db.conversations,
      )..where((t) => t.id.equals(parent.conversationId))).getSingleOrNull();
      if (conversation == null ||
          conversation.isDeleted ||
          conversation.syncId == null) {
        continue;
      }
      for (final row in remote) {
        if (row['user_id'] != owner ||
            row['sync_id'] != parent.syncId ||
            row['conversation_sync_id'] != conversation.syncId ||
            row['is_deleted'] != false) {
          continue;
        }
        final acknowledgedAt = DateTime.tryParse(
          row['updated_at'] as String? ?? '',
        );
        if (acknowledgedAt == null) continue;
        final matchingConversation = _db.selectOnly(_db.conversations)
          ..addColumns([_db.conversations.id])
          ..where(
            _db.conversations.id.equals(parent.conversationId) &
                _db.conversations.syncId.equals(conversation.syncId!) &
                _db.conversations.isDeleted.equals(false),
          );
        _verifyOwner(owner);
        // Existence evidence cannot acknowledge a pending edit or revive a
        // deleted/reidentified row. Keep the queue and its retry disposition.
        repaired +=
            await (_db.update(_db.messages)..where(
                  (t) =>
                      t.id.equals(parent.id) &
                      t.conversationId.isInQuery(matchingConversation) &
                      t.syncId.equals(parent.syncId!) &
                      t.isDeleted.equals(false) &
                      t.syncedAt.isNull(),
                ))
                .write(MessagesCompanion(syncedAt: Value(acknowledgedAt)));
        break;
      }
    }
    AppLogger.instance.event(
      LogEvents.syncAttachmentCycleTrace,
      fields: {
        'step': LogValue.token('held_parent_reconcile_completed'),
        'count': LogValue.count(parents.length),
        'completed': LogValue.count(repaired),
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
      },
      releaseVisible: true,
    );
  }

  Future<int> _heldAttachmentCount() async {
    final query =
        _db.select(_db.attachments).join([
          innerJoin(
            _db.messages,
            _db.messages.id.equalsExp(_db.attachments.messageId),
            useColumns: false,
          ),
        ])..where(
          _db.messages.isDeleted.equals(false) &
              _db.messages.pendingSync.equals(true) &
              _db.messages.syncedAt.isNull(),
        );
    var held = 0;
    for (final row in await query.get()) {
      if (await File(row.readTable(_db.attachments).filePath).exists()) {
        held++;
      }
    }
    return held;
  }

  Future<int> _syncedAttachmentParentCount() async {
    final count = _db.messages.id.count();
    final query = _db.selectOnly(_db.messages)
      ..addColumns([count])
      ..where(_acknowledgedAttachmentParent);
    return (await query.getSingle()).read(count)!;
  }

  Future<List<({Attachment attachment, String parentSyncId})>>
  _uploadableAttachments() async {
    // Keep parent admission in SQL: expanding a history-sized IN list exceeds
    // SQLite's variable budget and materializes unrelated message contents.
    final query =
        _db.select(_db.attachments).join([
            innerJoin(
              _db.messages,
              _db.messages.id.equalsExp(_db.attachments.messageId),
              useColumns: false,
            ),
          ])
          ..addColumns([_db.messages.syncId])
          ..where(_acknowledgedAttachmentParent);
    return (await query.get())
        .map(
          (row) => (
            attachment: row.readTable(_db.attachments),
            parentSyncId: row.read(_db.messages.syncId)!,
          ),
        )
        .toList(growable: false);
  }

  Future<int> _getPendingAttachmentCount({
    required bool includeUploads,
    required bool forTransferPhase,
  }) async {
    final ownerId = _ownedUserId();
    if (!_auth.isAuthenticated) return 0;
    if (!await _auth.ensureCurrentResetGeneration()) return 0;

    try {
      if (!forTransferPhase && await _syncedAttachmentParentCount() == 0) {
        return 0;
      }
      final eligible = await _uploadableAttachments();
      final uploadableIds = eligible.map((row) => row.attachment.id).toSet();
      final localAttachments = forTransferPhase
          ? await _db.select(_db.attachments).get()
          : eligible.map((row) => row.attachment).toList(growable: false);

      // Get ALL remote attachment syncIds (including deleted ones).
      // We include is_deleted records so we don't count orphan-cleaned
      // attachments as "pending uploads".
      final remoteAttachments = await SyncRemotePager.fetchAll(
        buildQuery: () => _supabase
            .from('sync_attachments')
            .select('sync_id, is_deleted, updated_at')
            .eq('user_id', ownerId),
        boundPage: _boundAttachmentPage('pending_count_inventory'),
      );

      final knownSyncIds = <String>{};
      final activeSyncIds = <String>{};
      for (final r in remoteAttachments as List) {
        final syncId = r['sync_id'] as String;
        knownSyncIds.add(syncId);
        if (r['is_deleted'] != true) {
          activeSyncIds.add(syncId);
        }
      }

      // Only files that still exist locally can be uploaded. Missing rows keep
      // their metadata, but must not remain permanently "pending".
      int pendingUploads = 0;
      final presentLocalSyncIds = <String>{};
      final shouldCountUploads =
          includeUploads && (!forTransferPhase || (_canUpload() && !_isWiping));
      for (final att in localAttachments) {
        if (!await File(att.filePath).exists()) continue;
        if (att.syncId != null) {
          presentLocalSyncIds.add(att.syncId!);
        }
        if (shouldCountUploads &&
            uploadableIds.contains(att.id) &&
            (att.syncId == null || !knownSyncIds.contains(att.syncId))) {
          pendingUploads++;
        }
      }

      // A cloud-backed row whose local bytes disappeared is a real pending
      // download even though its database record still exists.
      int pendingDownloads = 0;
      for (final syncId in activeSyncIds) {
        if (!presentLocalSyncIds.contains(syncId)) {
          pendingDownloads++;
        }
      }

      return pendingUploads + pendingDownloads;
    } on BoundedRemoteTimeout catch (e) {
      // This count only sizes the progress bar, and its callers in
      // SyncProgressReporter do not catch. Rethrowing would let an advisory
      // estimate abort the whole sync cycle through sync()'s main catch, which
      // is a far worse outcome than an understated total. boundedRemote has
      // already emitted sync.pull.timed_out for the page that stalled.
      AppLogger.instance.event(
        LogEvents.syncRemoteCountTimedOut,
        fields: {'entity': LogValue.token('attachment')},
        error: e,
      );
      return 0;
    } catch (e) {
      AttachmentSyncOperation.requireCurrent();
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncRemoteCountDegraded,
        fields: {'entity': LogValue.token('attachment')},
        error: e,
      );
      return 0;
    }
  }
}
