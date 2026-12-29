// SPDX-License-Identifier: MIT
part of 'push_pipeline.dart';

/// Push handling for the encrypted agent_run entity. Split from the main
/// pipeline file the same way pull_pipeline_local_apply.dart is.
extension PushPipelineAgentRuns on PushPipeline {
  Future<void> _pushAgentRun(SyncQueueData op, {String? runId}) async {
    AppLogger.instance.event(
      LogEvents.syncPushItemTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('agent_run'),
        'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
        'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
        'operation': LogValue.name(op.operation),
        'phase': LogValue.token('started'),
      },
    );
    final run = await (_db.select(
      _db.agentRuns,
    )..where((t) => t.id.equals(op.entityId))).getSingleOrNull();
    if (run == null) return;
    if (!run.pendingSync) return;
    if (run.isDeleted != (op.operation == SyncOperation.delete)) {
      throw const _LocalSnapshotSuperseded();
    }

    String? conversationSyncId;
    if (run.conversationId != null) {
      final conversation = await (_db.select(
        _db.conversations,
      )..where((t) => t.id.equals(run.conversationId!))).getSingleOrNull();
      if (conversation != null) {
        if (conversation.syncId == null || conversation.syncId!.isEmpty) {
          throw Exception('Parent conversation not synced');
        }
        conversationSyncId = conversation.syncId;
      }
    }

    String? assistantMessageSyncId;
    if (run.assistantMessageId != null) {
      final message = await (_db.select(
        _db.messages,
      )..where((t) => t.id.equals(run.assistantMessageId!))).getSingleOrNull();
      assistantMessageSyncId = message?.syncId;
    }

    String? parentRunSyncId;
    if (run.parentRunId != null) {
      final parent = await (_db.select(
        _db.agentRuns,
      )..where((t) => t.id.equals(run.parentRunId!))).getSingleOrNull();
      parentRunSyncId = parent?.syncId;
    }

    final steps =
        await (_db.select(_db.agentRunSteps)
              ..where((t) => t.runId.equals(run.id))
              ..orderBy([(t) => OrderingTerm.asc(t.stepIndex)]))
            .get();
    final syncId = run.syncId ?? _uuid.v4();
    if (run.syncId == null) {
      final reserved = await _queueManager.reserveCreateSyncId(
        queueId: op.id,
        entityType: 'agent_run',
        entityId: run.id,
        localRevision: run.localRevision,
        syncId: syncId,
      );
      if (!reserved) throw const _LocalSnapshotSuperseded();
    }

    final pushedRevision = _expectedAckRevision(op);
    final encrypted = await _encryption.encryptAgentRun(
      run,
      steps,
      conversationSyncId: conversationSyncId,
      assistantMessageSyncId: assistantMessageSyncId,
      parentRunSyncId: parentRunSyncId,
      context: SyncCiphertextContext(
        ownerUserId: _requireOwner(),
        recordType: 'sync_agent_runs',
        recordId: syncId,
        revision: pushedRevision,
      ),
    );
    _requireOwner();
    await _boundedPushWrite(
      _supabase.from('sync_agent_runs').upsert({
        'user_id': _requireOwner(),
        'sync_id': syncId,
        'conversation_sync_id': conversationSyncId,
        'encrypted_data': encrypted.encryptedContent,
        'nonce': encrypted.nonce,
        'is_deleted': run.isDeleted,
        'revision': pushedRevision,
        'base_revision': _wireBaseRevision(op),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }, onConflict: 'user_id,sync_id'),
      op,
    );

    final ack = await _readServerSyncAck(
      'sync_agent_runs',
      syncId,
      op: op,
      expectedRevision: pushedRevision,
      expectedDeleted: run.isDeleted,
    );
    _requireOwner();
    final acknowledged =
        await (_db.update(_db.agentRuns)
              ..where((t) => t.id.equals(run.id))
              ..where((t) => t.localRevision.equals(run.localRevision))
              ..where((t) => t.isDeleted.equals(run.isDeleted)))
            .write(
              AgentRunsCompanion(
                syncId: Value(syncId),
                localRevision: Value(ack.revision),
                pendingSync: const Value(false),
              ),
            );
    if (acknowledged != 1) {
      _requireOwner();
      await _handleSupersededServerAck(op, ack.revision);
    }
    AppLogger.instance.event(
      LogEvents.syncPushItemTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('agent_run'),
        'rowRef': LogValue.ref(LogRef.rowId(run.id)),
        'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        'phase': LogValue.token('complete'),
      },
    );
  }
}
