// SPDX-License-Identifier: MIT
part of 'push_pipeline.dart';

/// Pushes conversations with the shared owner and revision rules.
extension PushPipelineConversations on PushPipeline {
  Future<bool> _pushConversation(SyncQueueData op, {String? runId}) async {
    final conversation = await (_db.select(
      _db.conversations,
    )..where((t) => t.id.equals(op.entityId))).getSingleOrNull();

    if (conversation == null) {
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('conversation'),
          'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
          'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
          'phase': LogValue.token('skipped'),
          'reason': LogValue.token('local_missing'),
        },
      );
      return true;
    }
    if (conversation.kind != ConversationKind.local) {
      _requireOwner();
      await (_db.update(_db.conversations)
            ..where((t) => t.id.equals(conversation.id)))
          .write(const ConversationsCompanion(pendingSync: Value(false)));
      return false;
    }
    if (!conversation.pendingSync) return true;
    if (conversation.isDeleted != (op.operation == SyncOperation.delete)) {
      throw const _LocalSnapshotSuperseded();
    }
    if (conversation.isDeleted && conversation.syncId == null) {
      _requireOwner();
      final acknowledged =
          await (_db.update(_db.conversations)
                ..where((t) => t.id.equals(conversation.id))
                ..where(
                  (t) => t.localRevision.equals(conversation.localRevision),
                )
                ..where((t) => t.isDeleted.equals(true)))
              .write(const ConversationsCompanion(pendingSync: Value(false)));
      if (acknowledged != 1) throw const _LocalSnapshotSuperseded();
      return true;
    }

    final syncId = conversation.syncId ?? _uuid.v4();
    if (conversation.syncId == null) {
      final reserved = await _queueManager.reserveCreateSyncId(
        queueId: op.id,
        entityType: 'conversation',
        entityId: conversation.id,
        localRevision: conversation.localRevision,
        syncId: syncId,
      );
      if (!reserved) throw const _LocalSnapshotSuperseded();
    }

    if (conversation.isBookmarked) {
      await ConversationPreferencesStore(
        _db,
      ).backfill(conversation.copyWith(syncId: Value(syncId)));
    }

    String? folderSyncId = await _folderSyncIdForConversation?.call(
      conversation,
    );
    if (_folderSyncIdForConversation == null && conversation.folderId != null) {
      final folder = await (_db.select(
        _db.folders,
      )..where((t) => t.id.equals(conversation.folderId!))).getSingleOrNull();
      folderSyncId = folder?.syncId;
    }

    String? systemPromptName;
    String? systemPromptSyncId;
    if (conversation.systemPromptId != null) {
      final prompt =
          await (_db.select(_db.systemPrompts)
                ..where((t) => t.id.equals(conversation.systemPromptId!))
                ..where((t) => t.isDeleted.equals(false)))
              .getSingleOrNull();
      systemPromptName = prompt?.name;
      systemPromptSyncId = prompt?.syncId;
    }

    final pushedRevision = _expectedAckRevision(op);
    final encrypted = await _encryption.encryptConversation(
      conversation,
      context: SyncCiphertextContext(
        ownerUserId: _requireOwner(),
        recordType: 'sync_conversations',
        recordId: syncId,
        revision: pushedRevision,
      ),
      folderSyncId: folderSyncId,
      systemPromptName: systemPromptName,
      systemPromptSyncId: systemPromptSyncId,
    );

    final nowUtc = DateTime.now().toUtc().toIso8601String();
    if (op.operation == SyncOperation.delete) {
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('conversation'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'phase': LogValue.token('write'),
          'deleted': LogValue.flag(true),
          'revision': LogValue.number(pushedRevision),
          'updatedAt': LogValue.token(nowUtc),
        },
      );
      _requireOwner();
      await _boundedPushWrite(
        _supabase.from('sync_conversations').upsert({
          'user_id': _requireOwner(),
          'sync_id': syncId,
          'encrypted_data': encrypted.encryptedContent,
          'nonce': encrypted.nonce,
          'is_deleted': true,
          'revision': pushedRevision,
          'base_revision': _wireBaseRevision(op),
          'updated_at': nowUtc,
        }, onConflict: 'user_id,sync_id'),
        op,
      );
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('conversation'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'phase': LogValue.token('write_complete'),
          'deleted': LogValue.flag(true),
        },
      );
    } else {
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('conversation'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'phase': LogValue.token('write'),
          'deleted': LogValue.flag(false),
          'revision': LogValue.number(pushedRevision),
          'updatedAt': LogValue.token(nowUtc),
        },
      );
      _requireOwner();
      await _boundedPushWrite(
        _supabase.from('sync_conversations').upsert({
          'user_id': _requireOwner(),
          'sync_id': syncId,
          'encrypted_data': encrypted.encryptedContent,
          'nonce': encrypted.nonce,
          'is_deleted': false,
          'revision': pushedRevision,
          'base_revision': _wireBaseRevision(op),
          'updated_at': nowUtc,
        }, onConflict: 'user_id,sync_id'),
        op,
      );
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('conversation'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'phase': LogValue.token('write_complete'),
          'deleted': LogValue.flag(false),
        },
      );
    }

    final ack = await _readServerSyncAck(
      'sync_conversations',
      syncId,
      op: op,
      expectedRevision: _expectedAckRevision(op),
      expectedDeleted: conversation.isDeleted,
    );
    final acknowledgedRevision = ack.revision;
    final pushedData = conversation.isDeleted
        ? null
        : await _encryption.decryptConversation(
            encrypted,
            context: SyncCiphertextContext(
              ownerUserId: _requireOwner(),
              recordType: 'sync_conversations',
              recordId: syncId,
              revision: pushedRevision,
            ),
          );
    // The row, queued base and its proof must survive a crash together.
    var superseded = false;
    await _db.transaction(() async {
      if (pushedData != null) {
        _requireOwner();
        await ConversationConflictBase(
          _db,
        ).remember(syncId, acknowledgedRevision, pushedData);
      }
      _requireOwner();
      final acknowledged =
          await (_db.update(_db.conversations)
                ..where((t) => t.id.equals(conversation.id))
                ..where(
                  (t) => t.localRevision.equals(conversation.localRevision),
                )
                ..where((t) => t.isDeleted.equals(conversation.isDeleted)))
              .write(
                ConversationsCompanion(
                  syncId: Value(syncId),
                  syncedAt: Value(_ackedSyncedAt(ack)),
                  localRevision: Value(acknowledgedRevision),
                  pendingSync: const Value(false),
                ),
              );
      if (acknowledged != 1) {
        _requireOwner();
        await _queueManager.advanceBaseRevisionAfterAck(
          queueId: op.id,
          expectedBaseRevision: op.baseRevision,
          acknowledgedRevision: acknowledgedRevision,
        );
        superseded = true;
      }
    });
    // Throw only after the receipt and newer mutation's recovered base commit.
    if (superseded) throw const _LocalSnapshotSuperseded();
    return true;
  }
}
