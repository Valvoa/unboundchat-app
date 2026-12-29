// SPDX-License-Identifier: MIT
part of 'push_pipeline.dart';

/// Pushes agent memories with the shared owner and revision rules.
extension PushPipelineAgentMemories on PushPipeline {
  Future<void> _pushAgentMemory(SyncQueueData op, {String? runId}) async {
    AppLogger.instance.event(
      LogEvents.syncPushItemTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('agent_memory'),
        'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
        'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
        'operation': LogValue.name(op.operation),
        'phase': LogValue.token('started'),
      },
    );
    final memory = await (_db.select(
      _db.agentMemories,
    )..where((t) => t.id.equals(op.entityId))).getSingleOrNull();

    if (memory == null) {
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('agent_memory'),
          'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
          'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
          'phase': LogValue.token('skipped'),
          'reason': LogValue.token('local_missing'),
        },
      );
      return;
    }
    if (!memory.pendingSync) return;
    if (memory.isDeleted != (op.operation == SyncOperation.delete)) {
      throw const _LocalSnapshotSuperseded();
    }
    // These stay on this device: a type that never syncs, a memory of a Hermes
    // chat, and an unsent one whose parent reference was cleared or whose chat
    // or project was deleted before it got a sync id (it never gets one).
    final conversation = memory.conversationId == null
        ? null
        : await (_db.select(_db.conversations)
                ..where((t) => t.id.equals(memory.conversationId!)))
              .getSingleOrNull();
    final project = memory.projectId == null
        ? null
        : await (_db.select(
            _db.projects,
          )..where((t) => t.id.equals(memory.projectId!))).getSingleOrNull();
    final projectSyncId = project?.syncId;
    final projectUnsynced =
        memory.projectId != null && (projectSyncId ?? '').isEmpty;
    final routeGone = switch (memory.scope) {
      AgentMemoryScope.project => memory.projectId == null,
      AgentMemoryScope.conversation => memory.conversationId == null,
      _ => false,
    };
    if (!isSyncableAgentMemoryType(memory.type) ||
        (conversation?.kind ?? ConversationKind.local) !=
            ConversationKind.local ||
        memory.syncId == null &&
            (memory.isDeleted ||
                routeGone ||
                (conversation?.isDeleted ?? false) &&
                    (conversation?.syncId ?? '').isEmpty ||
                projectUnsynced && (project?.isDeleted ?? true))) {
      _requireOwner();
      final acknowledged =
          await (_db.update(_db.agentMemories)
                ..where((t) => t.id.equals(memory.id))
                ..where((t) => t.localRevision.equals(memory.localRevision))
                ..where((t) => t.isDeleted.equals(memory.isDeleted)))
              .write(const AgentMemoriesCompanion(pendingSync: Value(false)));
      if (acknowledged != 1) throw const _LocalSnapshotSuperseded();
      return;
    }

    // Resolve scope-routing parents to their sync ids. Unlike tool_data
    // (conversation-only), an AgentMemory can be global, project-, or
    // conversation-scoped. Global rows carry no routing parent; the columns
    // stay null. If a routing parent exists locally but isn't synced yet we
    // defer via the exact string drain() recognizes, so the memory is skipped
    // this round and retried once the parent has a syncId.
    String? conversationSyncId;
    if (memory.conversationId != null) {
      if (conversation == null ||
          conversation.syncId == null ||
          conversation.syncId!.isEmpty ||
          (conversation.syncedAt == null && conversation.pendingSync)) {
        throw Exception('Parent conversation not synced');
      }
      conversationSyncId = conversation.syncId;
    }

    // Projects assign a local syncId at creation but have no server sync
    // table; a null/empty syncId means a legacy pre-sync-column project.
    // Defer via the same recognized string until it has a stable id.
    if (projectUnsynced) throw Exception('Parent conversation not synced');

    final syncId = memory.syncId ?? _uuid.v4();
    if (memory.syncId == null) {
      final reserved = await _queueManager.reserveCreateSyncId(
        queueId: op.id,
        entityType: 'agent_memory',
        entityId: memory.id,
        localRevision: memory.localRevision,
        syncId: syncId,
      );
      if (!reserved) throw const _LocalSnapshotSuperseded();
    }

    final pushedRevision = _expectedAckRevision(op);
    final encrypted = await _encryption.encryptAgentMemory(
      memory,
      context: SyncCiphertextContext(
        ownerUserId: _requireOwner(),
        recordType: 'sync_agent_memories',
        recordId: syncId,
        revision: pushedRevision,
      ),
    );

    final nowUtc = DateTime.now().toUtc().toIso8601String();
    if (op.operation == SyncOperation.delete) {
      _requireOwner();
      await _boundedPushWrite(
        _supabase.from('sync_agent_memories').upsert({
          'user_id': _requireOwner(),
          'sync_id': syncId,
          'conversation_sync_id': conversationSyncId,
          'project_sync_id': projectSyncId,
          'encrypted_data': encrypted.encryptedContent,
          'nonce': encrypted.nonce,
          'is_deleted': true,
          'revision': pushedRevision,
          'base_revision': _wireBaseRevision(op),
          'updated_at': nowUtc,
        }, onConflict: 'user_id,sync_id'),
        op,
      );
    } else {
      _requireOwner();
      await _boundedPushWrite(
        _supabase.from('sync_agent_memories').upsert({
          'user_id': _requireOwner(),
          'sync_id': syncId,
          'conversation_sync_id': conversationSyncId,
          'project_sync_id': projectSyncId,
          'encrypted_data': encrypted.encryptedContent,
          'nonce': encrypted.nonce,
          'is_deleted': false,
          'revision': pushedRevision,
          'base_revision': _wireBaseRevision(op),
          'updated_at': nowUtc,
        }, onConflict: 'user_id,sync_id'),
        op,
      );
    }

    final ack = await _readServerSyncAck(
      'sync_agent_memories',
      syncId,
      op: op,
      expectedRevision: _expectedAckRevision(op),
      expectedDeleted: memory.isDeleted,
    );
    final acknowledgedRevision = ack.revision;
    _requireOwner();
    final acknowledged =
        await (_db.update(_db.agentMemories)
              ..where((t) => t.id.equals(memory.id))
              ..where((t) => t.localRevision.equals(memory.localRevision))
              ..where((t) => t.isDeleted.equals(memory.isDeleted)))
            .write(
              AgentMemoriesCompanion(
                syncId: Value(syncId),
                localRevision: Value(acknowledgedRevision),
                pendingSync: const Value(false),
              ),
            );
    if (acknowledged != 1) {
      _requireOwner();
      await _handleSupersededServerAck(op, acknowledgedRevision);
    }
    AppLogger.instance.event(
      LogEvents.syncPushItemTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('agent_memory'),
        'rowRef': LogValue.ref(LogRef.rowId(memory.id)),
        'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        'phase': LogValue.token('complete'),
      },
    );
  }
}
