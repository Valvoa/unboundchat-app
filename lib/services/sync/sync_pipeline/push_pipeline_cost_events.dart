// SPDX-License-Identifier: MIT
part of 'push_pipeline.dart';

/// Push handling for cost events, the one entity with no server acknowledgement read.
///
/// Split out of the main pipeline file the same way
/// push_pipeline_agent_runs.dart and pull_pipeline_local_apply.dart are: this
/// is a pure move, and the members stay private to the library.
extension PushPipelineCostEvents on PushPipeline {
  Future<void> _pushCostEvent(SyncQueueData op, {String? runId}) async {
    AppLogger.instance.event(
      LogEvents.syncPushItemTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('cost_event'),
        'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
        'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
        'phase': LogValue.token('started'),
      },
    );
    final costEvent = await (_db.select(
      _db.costEvents,
    )..where((t) => t.id.equals(op.entityId))).getSingleOrNull();

    if (costEvent == null) {
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('cost_event'),
          'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
          'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
          'phase': LogValue.token('skipped'),
          'reason': LogValue.token('local_missing'),
        },
      );
      return;
    }

    var conversationSyncId = costEvent.conversationSyncId;
    final localConversationId = localConversationIdFromCostReference(
      conversationSyncId,
    );
    if (localConversationId != null) {
      final conversation =
          await (_db.select(_db.conversations)
                ..where((table) => table.id.equals(localConversationId)))
              .getSingleOrNull();
      if (conversation != null && conversation.syncId == null) {
        throw StateError('Cost event parent conversation not synced');
      }
      conversationSyncId = conversation?.syncId;
      await (_db.update(
        _db.costEvents,
      )..where((table) => table.id.equals(costEvent.id))).write(
        CostEventsCompanion(conversationSyncId: Value(conversationSyncId)),
      );
    }

    var syncId = costEvent.syncId;
    if (syncId == null) {
      syncId = _uuid.v4();
      final reserved =
          await (_db.update(_db.costEvents)
                ..where((t) => t.id.equals(costEvent.id))
                ..where((t) => t.syncId.isNull()))
              .write(CostEventsCompanion(syncId: Value(syncId)));
      if (reserved != 1) throw const _LocalSnapshotSuperseded();
    }
    final nowUtc = DateTime.now().toUtc().toIso8601String();

    await _boundedPushWrite(
      _supabase.from('sync_cost_events').upsert({
        'user_id': _auth.userId,
        'sync_id': syncId,
        'conversation_sync_id': conversationSyncId,
        'message_sync_id': costEvent.messageSyncId,
        'api_key_hash': costEvent.apiKeyHash,
        'model_id': costEvent.modelId,
        'cost': costEvent.cost,
        'search_cost': costEvent.searchCost,
        'prompt_tokens': costEvent.promptTokens,
        'completion_tokens': costEvent.completionTokens,
        'generation_id': costEvent.generationId,
        'event_created_at': costEvent.createdAt.toUtc().toIso8601String(),
        'revision': 1,
        'updated_at': nowUtc,
      }, onConflict: 'user_id,sync_id'),
      op,
    );

    await (_db.update(_db.costEvents)..where((t) => t.id.equals(costEvent.id)))
        .write(const CostEventsCompanion(pendingSync: Value(false)));

    AppLogger.instance.event(
      LogEvents.syncPushItemTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('cost_event'),
        'rowRef': LogValue.ref(LogRef.rowId(costEvent.id)),
        'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        'phase': LogValue.token('complete'),
      },
    );
  }
}
