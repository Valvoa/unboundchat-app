// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:drift/drift.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/cascade_delete.dart';
import '../../../core/database/database.dart';
import '../../../core/database/local_file_cleanup.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/database/tables.dart' hide SyncState;
import '../../../core/utils/log_ref.dart';
import '../../../core/performance/ui_work_context.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../attachment_sync_operation.dart';
import '../bounded_postgrest.dart';
import '../conversation_preference_sync.dart';
import '../../../core/database/conversation_preferences_store.dart';
import '../sync_auth_service.dart';
import '../sync_encryption_service.dart';
import '../sync_identity_guard.dart';
import '../sync_log.dart';
import '../sync_queue_manager.dart';
import '../sync_remote_pager.dart';
import '../sync_service.dart'
    show
        SyncResult,
        SyncQuarantinedRow,
        SyncBlockReason,
        SyncStatusReason,
        SyncReasonException;
import 'pull_pipeline_tool_data.dart';
import 'pull_pipeline_agent_memories.dart';
import 'entity_pull_loop.dart';
import 'pull_pipeline_folders.dart';
import 'pull_pipeline_cost_events.dart';
import 'cursor_manager.dart';
import 'local_row_applier.dart';
import 'legacy_bootstrap_reconciler.dart';
import 'pull_pipeline_orphan_cleanup.dart';
import 'pull_pipeline_conversation_base.dart';
import 'pull_pipeline_context.dart';
import 'sync_state_machine.dart';

part 'pull_pipeline_conversations.dart';
part 'pull_pipeline_messages.dart';
part 'pull_pipeline_agent_runs.dart';

/// Incoming change pipeline: cursor read -> fetch -> decrypt -> apply -> cursor advance.
///
/// Drains incoming server changes for one sync cycle. Processes entity types
/// in dependency order (per `docs/sync_protocol.md`):
///
///   1. folders
///   2. conversations (depends on folders for parent FK)
///   3. messages (depends on conversations)
///   4. agent_runs (may depend on conversations and messages)
///   5. tool_data (depends on conversations)
///   6. agent_memories (may be conversation- or project-scoped)
///   7. cost_events (depends on conversations + messages, but used for analytics)
///
/// For each type, the cursor is read via [CursorManager.getLastSync], the
/// remote fetch is issued with a 5-second overlap (`since - 5s`), each row is
/// decrypted via `SyncEncryptionService`, and the resulting plaintext is
/// dispatched to a `_createLocalX` or `_updateLocalX` apply method. The cursor
/// advances only through rows that were safely applied or safely skipped as
/// already-current.
///
/// ### Conflict resolution
///
/// Conflict decisions live inline in `_pullConversations` and `_pullMessages`:
/// - Remote revision > local: accept remote. If a conversation/message had
///   pending local changes, create a `[Sync Conflict]` copy before applying
///   the server winner.
/// - Remote tombstone: delete wins. Pending conversation/message content is
///   preserved as a conflict copy first.
/// - Same revision + server timestamp > local syncedAt + no pending changes:
///   accept remote (this is the read-status update path used by
///   `syncLastReadAt`, which doesn't bump revision).
/// - Otherwise: skip.
///
/// ### Decryption failure handling
///
/// Any decryption or apply failure stops the current entity pull and leaves
/// the cursor at the last safely processed row so the failed row is retried.
///
/// ### Orphan cleanup
///
/// [cleanupOrphans] runs after a successful pull to catch cascade-delete bugs
/// (orphan messages whose conversation is deleted, orphan attachments without
/// a parent message, orphan tool_data without a parent conversation). It logs
/// a WARNING with the count; if it ever finds orphans, that signals a delete
/// path missed a cascade.
///
/// See `docs/sync_protocol.md` for the end-to-end push/pull mental model.
class PullPipeline {
  final PullContext _context;
  late final LegacyBootstrapReconciler _legacyBootstrap =
      LegacyBootstrapReconciler(_context);
  late final OrphanCleanup _orphanCleanup = OrphanCleanup(_context);
  late final LocalRowApplier _localRows = LocalRowApplier(_context);

  Future<SyncResult> _pullFolders(
    DateTime? since, {
    PullWindow? v2Window,
    Set<String>? syncIds,
    bool persistCursor = true,
    VoidCallback? onItemCompleted,
    String? runId,
  }) => EntityPullLoop(_context).run(
    FolderPullSpec(_context, _localRows),
    since,
    v2Window: v2Window,
    syncIds: syncIds,
    persistCursor: persistCursor,
    onItemCompleted: onItemCompleted,
    runId: runId,
  );

  Future<SyncResult> _pullCostEvents(
    DateTime? since, {
    PullWindow? v2Window,
    Set<String>? syncIds,
    bool persistCursor = true,
    VoidCallback? onItemCompleted,
    String? runId,
  }) => EntityPullLoop(_context).run(
    CostEventPullSpec(_context),
    since,
    v2Window: v2Window,
    syncIds: syncIds,
    persistCursor: persistCursor,
    onItemCompleted: onItemCompleted,
    runId: runId,
  );

  Future<SyncResult> _pullToolData(
    DateTime? since, {
    PullWindow? v2Window,
    Set<String>? syncIds,
    bool persistCursor = true,
    VoidCallback? onItemCompleted,
    String? runId,
  }) => EntityPullLoop(_context).run(
    ToolDataPullSpec(_context, _localRows),
    since,
    v2Window: v2Window,
    syncIds: syncIds,
    persistCursor: persistCursor,
    onItemCompleted: onItemCompleted,
    runId: runId,
  );

  Future<SyncResult> _pullAgentMemories(
    DateTime? since, {
    PullWindow? v2Window,
    Set<String>? syncIds,
    bool persistCursor = true,
    VoidCallback? onItemCompleted,
    String? runId,
  }) => EntityPullLoop(_context).run(
    AgentMemoryPullSpec(_context, _localRows),
    since,
    v2Window: v2Window,
    syncIds: syncIds,
    persistCursor: persistCursor,
    onItemCompleted: onItemCompleted,
    runId: runId,
  );

  // Keep entity apply calls on the existing database boundary.
  AppDatabase get _db => _context.db;
  CursorManager get _cursors => _context.cursors;
  SyncQueueManager get _queueManager => _context.queueManager;
  Set<String> get _quarantinedConversationSyncIds =>
      _context.quarantinedConversationSyncIds;
  Set<String> get _quarantinedFolderSyncIds =>
      _context.quarantinedFolderSyncIds;
  final SyncStateMachine _state;

  PullPipeline({
    required AppDatabase db,
    required SyncEncryptionService encryption,
    required SyncAuthService auth,
    required SyncQueueManager queueManager,
    required SupabaseClient supabase,
    required CursorManager cursors,
    required SyncStateMachine state,
    SyncIdentityGuard? ownershipGuard,
    SyncTimeouts timeouts = const SyncTimeouts(),
    bool preferProjects = false,
  }) : _context = PullContext(
         db: db,
         encryption: encryption,
         auth: auth,
         queueManager: queueManager,
         supabase: supabase,
         cursors: cursors,
         ownershipGuard: ownershipGuard,
         timeouts: timeouts,
         preferProjects: preferProjects,
       ),
       _state = state;

  /// Create a recovered parent using the same mapper as incremental pulls.
  Future<void> createLocalConversation(
    String syncId,
    Map<String, dynamic> data,
    int revision, {
    String? runId,
  }) {
    Future<void> apply() => _localRows.createLocalConversation(
      syncId,
      data,
      revision,
      runId: runId,
    );

    if (AttachmentSyncOperation.current == null) return apply();
    // Attachment retry skips an existing parent. Commit its legacy bookmark
    // mirror with the parent so cancellation cannot strand the mirror.
    return _db.transaction(() async {
      _context.requireOwner();
      await apply();
      _context.requireOwner();
    });
  }

  /// Recover an attachment's older parent through the complete message mapper.
  /// This targeted insert never changes the incremental message cursor.
  Future<void> recoverLocalMessage(
    int conversationId,
    String syncId,
    Map<String, dynamic> data,
    int revision, {
    String? runId,
  }) async {
    _context.requireOwner();
    await _db.transaction(() async {
      _context.requireOwner();
      final existing = await (_db.select(
        _db.messages,
      )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
      _context.requireOwner();
      if (existing != null) return;
      await _localRows.createLocalMessage(
        conversationId,
        syncId,
        data,
        revision,
        runId: runId,
      );
      _context.requireOwner();
    });
  }

  Future<int> _countRemoteRows(
    String table,
    DateTime? since, {
    PullWindow? v2Window,
  }) {
    var query = _context.supabase
        .from(table)
        .count()
        .eq('user_id', _context.requireOwner());
    if (v2Window != null) {
      query = query.lte('change_seq', v2Window.upperInclusive.toString());
      if (v2Window.lowerExclusive > BigInt.zero) {
        query = query.gt('change_seq', v2Window.lowerExclusive.toString());
      }
    } else if (since != null) {
      query = query.gte(
        'updated_at',
        _context.nextPersistedSecond(since).toIso8601String(),
      );
    }
    return _context.boundedPullRead(
      query,
      entityType: table,
      operationName: 'count',
    );
  }

  /// Get count of remote items that need to be pulled since a given timestamp
  ///
  /// Counts from the next whole second after the stored cursor, NOT the
  /// 5-second safety buffer used by the actual pull queries. Drift persists
  /// DateTimes at whole-second precision, while Supabase retains sub-second
  /// precision. Counting directly from the truncated cursor would therefore
  /// show the same rows on every run. The pull overlap still fetches rows from
  /// the cursor second, so real same-second changes remain lossless.
  ///
  /// If the pull phase encounters extra items beyond this count, the
  /// existing progress-overflow safeguard adjusts totalItems upward.
  Future<Map<String, int>> getRemoteItemCounts(
    DateTime? folderSince,
    DateTime? convSince,
    DateTime? msgSince,
    DateTime? toolDataSince, {
    DateTime? costEventSince,
    DateTime? agentMemorySince,
    DateTime? agentRunSince,
    Map<String, SyncCursor>? typedCursors,
    BigInt? v2Horizon,
    String? runId,
  }) async {
    int folderCount = 0;
    int convCount = 0;
    int msgCount = 0;
    int toolDataCount = 0;
    int costEventCount = 0;
    int agentMemoryCount = 0;
    int agentRunCount = 0;

    try {
      folderCount = await _countRemoteRows(
        'sync_folders',
        folderSince,
        v2Window: _context.v2WindowFor(
          typedCursors?['folder'] ?? const SyncCursor.none(),
          v2Horizon,
        ),
      );
      convCount = await _countRemoteRows(
        'sync_conversations',
        convSince,
        v2Window: _context.v2WindowFor(
          typedCursors?['conversation'] ?? const SyncCursor.none(),
          v2Horizon,
        ),
      );
      msgCount = await _countRemoteRows(
        'sync_messages',
        msgSince,
        v2Window: _context.v2WindowFor(
          typedCursors?['message'] ?? const SyncCursor.none(),
          v2Horizon,
        ),
      );
      toolDataCount = await _countRemoteRows(
        'sync_tool_data',
        toolDataSince,
        v2Window: _context.v2WindowFor(
          typedCursors?['tool_data'] ?? const SyncCursor.none(),
          v2Horizon,
        ),
      );
      costEventCount = await _countRemoteRows(
        'sync_cost_events',
        costEventSince,
        v2Window: _context.v2WindowFor(
          typedCursors?['cost_event'] ?? const SyncCursor.none(),
          v2Horizon,
        ),
      );
      agentMemoryCount = await _countRemoteRows(
        'sync_agent_memories',
        agentMemorySince,
        v2Window: _context.v2WindowFor(
          typedCursors?['agent_memory'] ?? const SyncCursor.none(),
          v2Horizon,
        ),
      );
      agentRunCount = await _countRemoteRows(
        'sync_agent_runs',
        agentRunSince,
        v2Window: _context.v2WindowFor(
          typedCursors?['agent_run'] ?? const SyncCursor.none(),
          v2Horizon,
        ),
      );
    } on BoundedRemoteTimeout catch (e) {
      // Progress totals are advisory. The bounded page already emitted
      // sync.pull.timed_out; retain the existing zero-count fallback.
      AppLogger.instance.event(
        LogEvents.syncRemoteCountTimedOut,
        fields: {'runRef': LogValue.ref(SyncLog.runRef(runId))},
        error: e,
        localErrorDetail: true,
      );
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncRemoteCountDegraded,
        fields: {'runRef': LogValue.ref(SyncLog.runRef(runId))},
        error: e,
        localErrorDetail: true,
      );
    }

    return {
      'folder': folderCount,
      'conversation': convCount,
      'message': msgCount,
      'tool_data': toolDataCount,
      'cost_event': costEventCount,
      'agent_memory': agentMemoryCount,
      'agent_run': agentRunCount,
    };
  }

  Future<SyncResult> _pullEntityForCycle({
    required String entityType,
    required DateTime? since,
    required SyncCursor cursor,
    required BigInt? horizon,
    required bool needsBootstrap,
    VoidCallback? onItemCompleted,
    String? runId,
  }) async {
    final table = switch (entityType) {
      'folder' => 'sync_folders',
      'conversation' => 'sync_conversations',
      'message' => 'sync_messages',
      'tool_data' => 'sync_tool_data',
      'agent_memory' => 'sync_agent_memories',
      'agent_run' => 'sync_agent_runs',
      'cost_event' => 'sync_cost_events',
      _ => throw ArgumentError.value(entityType, 'entityType'),
    };

    final unresolvedRunParents = <int, String>{};

    Future<SyncResult> pull({
      required PullWindow? v2Window,
      Set<String>? syncIds,
      bool persistCursor = true,
    }) {
      return switch (entityType) {
        'folder' => _pullFolders(
          since,
          v2Window: v2Window,
          syncIds: syncIds,
          persistCursor: persistCursor,
          onItemCompleted: onItemCompleted,
          runId: runId,
        ),
        'conversation' => _pullConversations(
          since,
          v2Window: v2Window,
          syncIds: syncIds,
          persistCursor: persistCursor,
          onItemCompleted: onItemCompleted,
          runId: runId,
        ),
        'message' => _pullMessages(
          since,
          v2Window: v2Window,
          syncIds: syncIds,
          persistCursor: persistCursor,
          onItemCompleted: onItemCompleted,
          runId: runId,
        ),
        'tool_data' => _pullToolData(
          since,
          v2Window: v2Window,
          syncIds: syncIds,
          persistCursor: persistCursor,
          onItemCompleted: onItemCompleted,
          runId: runId,
        ),
        'agent_memory' => _pullAgentMemories(
          since,
          v2Window: v2Window,
          syncIds: syncIds,
          persistCursor: persistCursor,
          onItemCompleted: onItemCompleted,
          runId: runId,
        ),
        'agent_run' => _pullAgentRuns(
          since,
          unresolvedParentLinks: unresolvedRunParents,
          v2Window: v2Window,
          syncIds: syncIds,
          persistCursor: persistCursor,
          onItemCompleted: onItemCompleted,
          runId: runId,
        ),
        'cost_event' => _pullCostEvents(
          since,
          v2Window: v2Window,
          syncIds: syncIds,
          persistCursor: persistCursor,
          onItemCompleted: onItemCompleted,
          runId: runId,
        ),
        _ => throw ArgumentError.value(entityType, 'entityType'),
      };
    }

    if (horizon != null && needsBootstrap) {
      final bootstrapWindow = PullWindow(
        lowerExclusive: BigInt.zero,
        upperInclusive: horizon,
      );
      return _legacyBootstrap.reconcile(
        entityType: entityType,
        table: table,
        horizon: horizon,
        pullBySyncIds: (syncIds) => pull(
          v2Window: bootstrapWindow,
          syncIds: syncIds,
          persistCursor: false,
        ),
        runId: runId,
      );
    }

    return pull(v2Window: _context.v2WindowFor(cursor, horizon));
  }

  Future<SyncResult> apply({
    VoidCallback? onItemCompleted,
    String? runId,
    BigInt? committedHorizon,
    Set<String> resetEntityTypes = const {},
  }) async {
    _context.requireOwner();
    // Retry committed debt even when a later remote stage cannot complete.
    await reclaimLocalFileCleanupIntents(
      _db,
      requireCurrent: () {
        _context.requireOwner();
      },
    );
    int pulledCount = 0;
    int conflictCount = 0;
    final quarantinedRows = <SyncQuarantinedRow>[];
    // Fresh cycle: parents quarantined by an earlier run may have been
    // repaired since, so their children must not inherit stale quarantine.
    _quarantinedConversationSyncIds.clear();
    _quarantinedFolderSyncIds.clear();
    // Each cycle re-proves the session key rather than trusting a previous
    // run's verdict, so a passphrase rotated between runs still aborts.
    _context.sessionKeyProven = false;

    try {
      final v2Horizon =
          committedHorizon ?? await _context.negotiateV2Horizon(runId: runId);
      final typedCursors = <String, SyncCursor>{
        'conversation_preference': await _cursors.getCursor(
          'conversation_preference',
        ),
        'folder': await _cursors.getCursor('folder'),
        'conversation': await _cursors.getCursor('conversation'),
        'message': await _cursors.getCursor('message'),
        'tool_data': await _cursors.getCursor('tool_data'),
        'agent_memory': await _cursors.getCursor('agent_memory'),
        'agent_run': await _cursors.getCursor('agent_run'),
        'cost_event': await _cursors.getCursor('cost_event'),
      };
      // A device that has already advanced to v2 must never silently fall back
      // to the v1 timestamp cursor: v1 is applied as `updated_at > cursor`, so
      // any row committed out of timestamp order below the v2 position is
      // skipped permanently. A horizon RPC that fails transiently (or is
      // rolled back) would otherwise downgrade the device without a trace.
      // Failing the run keeps the v2 cursor intact and retries next cycle.
      if (v2Horizon == null &&
          typedCursors.values.any((cursor) => cursor.isV2)) {
        final downgraded = typedCursors.entries
            .where((entry) => entry.value.isV2)
            .map((entry) => entry.key)
            .join(', ');
        AppLogger.instance.event(
          LogEvents.syncPullBlocked,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'reason': LogValue.token('v1_downgrade'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.syncChangeHorizonUnavailable,
            ),
            'entityTypes': LogValue.token(downgraded),
          },
        );
        return SyncResult.failure(SyncBlockReason.changeHorizonUnavailable);
      }

      // Recovery must negotiate with the original cursors still present.
      // Clearing first would erase the evidence that forbids a v1 downgrade
      // when the horizon RPC is temporarily unavailable.
      if (resetEntityTypes.isNotEmpty) {
        _context.requireOwner();
        await _cursors.clearFor(resetEntityTypes);
        for (final entityType in resetEntityTypes) {
          if (typedCursors.containsKey(entityType)) {
            typedCursors[entityType] = const SyncCursor.none();
          }
        }
        AppLogger.instance.event(
          LogEvents.syncCursorAdvanceTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'reason': LogValue.token('attempted_create_recovery'),
            'count': LogValue.count(resetEntityTypes.length),
          },
        );
      }

      pulledCount += await ConversationPreferenceSync(
        db: _db,
        encryption: _context.encryption,
        supabase: _context.supabase,
        guard: _context.ownershipGuard,
        timeouts: _context.timeouts,
      ).pull(v2Horizon);

      final needsV2Bootstrap = <String, bool>{
        for (final entityType in typedCursors.keys)
          entityType:
              v2Horizon != null && await _cursors.needsV2Bootstrap(entityType),
      };

      // Get last sync times for each entity type
      final lastFolderSync = await _cursors.getLastSync('folder');
      final lastConvSync = await _cursors.getLastSync('conversation');
      final lastMsgSync = await _cursors.getLastSync('message');

      // Get counts of items to download (for progress display)
      final lastToolDataSync = await _cursors.getLastSync('tool_data');
      final lastCostEventSync = await _cursors.getLastSync('cost_event');
      final lastAgentMemorySync = await _cursors.getLastSync('agent_memory');
      final lastAgentRunSync = await _cursors.getLastSync('agent_run');
      final remoteCounts = await getRemoteItemCounts(
        lastFolderSync,
        lastConvSync,
        lastMsgSync,
        lastToolDataSync,
        costEventSince: lastCostEventSync,
        agentMemorySince: lastAgentMemorySync,
        agentRunSince: lastAgentRunSync,
        typedCursors: typedCursors,
        v2Horizon: v2Horizon,
        runId: runId,
      );
      final totalFolders = remoteCounts['folder'] ?? 0;
      final totalConvs = remoteCounts['conversation'] ?? 0;
      final totalMsgs = remoteCounts['message'] ?? 0;
      final totalToolData = remoteCounts['tool_data'] ?? 0;
      final totalCostEvents = remoteCounts['cost_event'] ?? 0;
      final totalAgentMemories = remoteCounts['agent_memory'] ?? 0;
      final totalAgentRuns = remoteCounts['agent_run'] ?? 0;
      final totalItems =
          totalFolders +
          totalConvs +
          totalMsgs +
          totalToolData +
          totalCostEvents +
          totalAgentMemories +
          totalAgentRuns;

      AppLogger.instance.event(
        LogEvents.syncPullTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'phase': LogValue.token('started'),
          'folders': LogValue.count(totalFolders),
          'conversations': LogValue.count(totalConvs),
          'messages': LogValue.count(totalMsgs),
          'toolData': LogValue.count(totalToolData),
        },
      );

      // Update status with download counts
      if (totalItems > 0) {
        _state.setStatus(
          _state.currentStatus.copyWith(
            reason: SyncStatusReason.downloadingChanges,
            downloadingFolders: totalFolders,
            downloadingConversations: totalConvs,
            downloadingMessages: totalMsgs,
          ),
        );
      }

      // Pull folders first (so conversations can reference them)
      final folderResult = await _pullEntityForCycle(
        entityType: 'folder',
        since: lastFolderSync,
        cursor: typedCursors['folder']!,
        horizon: v2Horizon,
        needsBootstrap: needsV2Bootstrap['folder']!,
        onItemCompleted: onItemCompleted,
        runId: runId,
      );
      if (!folderResult.success) {
        return _context.failedEntityPull('folders', folderResult);
      }
      quarantinedRows.addAll(folderResult.quarantined);
      pulledCount += folderResult.pulledCount;
      conflictCount += folderResult.conflictCount;

      // Pull conversations (after folders to resolve folder references)
      final convResult = await _pullEntityForCycle(
        entityType: 'conversation',
        since: lastConvSync,
        cursor: typedCursors['conversation']!,
        horizon: v2Horizon,
        needsBootstrap: needsV2Bootstrap['conversation']!,
        onItemCompleted: onItemCompleted,
        runId: runId,
      );
      if (!convResult.success) {
        return _context.failedEntityPull('conversations', convResult);
      }
      quarantinedRows.addAll(convResult.quarantined);
      pulledCount += convResult.pulledCount;
      conflictCount += convResult.conflictCount;

      // Pull messages (after conversations to ensure parents exist)
      final msgResult = await _pullEntityForCycle(
        entityType: 'message',
        since: lastMsgSync,
        cursor: typedCursors['message']!,
        horizon: v2Horizon,
        needsBootstrap: needsV2Bootstrap['message']!,
        onItemCompleted: onItemCompleted,
        runId: runId,
      );
      if (!msgResult.success) {
        return _context.failedEntityPull('messages', msgResult);
      }
      quarantinedRows.addAll(msgResult.quarantined);
      pulledCount += msgResult.pulledCount;
      conflictCount += msgResult.conflictCount;

      // Pull terminal agent runs after messages so their optional parent
      // references can be resolved.
      final agentRunResult = await _pullEntityForCycle(
        entityType: 'agent_run',
        since: lastAgentRunSync,
        cursor: typedCursors['agent_run']!,
        horizon: v2Horizon,
        needsBootstrap: needsV2Bootstrap['agent_run']!,
        onItemCompleted: onItemCompleted,
        runId: runId,
      );
      if (!agentRunResult.success) {
        return _context.failedEntityPull('agent runs', agentRunResult);
      }
      quarantinedRows.addAll(agentRunResult.quarantined);
      pulledCount += agentRunResult.pulledCount;
      conflictCount += agentRunResult.conflictCount;

      // Pull tool data (after conversations to ensure parents exist)
      final toolDataResult = await _pullEntityForCycle(
        entityType: 'tool_data',
        since: lastToolDataSync,
        cursor: typedCursors['tool_data']!,
        horizon: v2Horizon,
        needsBootstrap: needsV2Bootstrap['tool_data']!,
        onItemCompleted: onItemCompleted,
        runId: runId,
      );
      if (!toolDataResult.success) {
        return _context.failedEntityPull('tool data', toolDataResult);
      }
      quarantinedRows.addAll(toolDataResult.quarantined);
      pulledCount += toolDataResult.pulledCount;
      conflictCount += toolDataResult.conflictCount;

      // Pull agent memories (after conversations/projects so scope-routing
      // parents can be resolved to local ids)
      final agentMemoryResult = await _pullEntityForCycle(
        entityType: 'agent_memory',
        since: lastAgentMemorySync,
        cursor: typedCursors['agent_memory']!,
        horizon: v2Horizon,
        needsBootstrap: needsV2Bootstrap['agent_memory']!,
        onItemCompleted: onItemCompleted,
        runId: runId,
      );
      if (!agentMemoryResult.success) {
        return _context.failedEntityPull('agent memories', agentMemoryResult);
      }
      quarantinedRows.addAll(agentMemoryResult.quarantined);
      pulledCount += agentMemoryResult.pulledCount;
      conflictCount += agentMemoryResult.conflictCount;

      // Pull cost events (after messages - references message syncIds)
      // lastCostEventSync already resolved above for remote count
      final costEventResult = await _pullEntityForCycle(
        entityType: 'cost_event',
        since: lastCostEventSync,
        cursor: typedCursors['cost_event']!,
        horizon: v2Horizon,
        needsBootstrap: needsV2Bootstrap['cost_event']!,
        onItemCompleted: onItemCompleted,
        runId: runId,
      );
      if (!costEventResult.success) {
        return _context.failedEntityPull('cost events', costEventResult);
      }
      quarantinedRows.addAll(costEventResult.quarantined);
      pulledCount += costEventResult.pulledCount;

      await ConversationPreferencesStore(_db).applyAll();
      await reclaimLocalFileCleanupIntents(
        _db,
        requireCurrent: () {
          _context.requireOwner();
        },
      );

      // Clear download counts after completion
      _state.setStatus(
        _state.currentStatus.copyWith(
          downloadingFolders: 0,
          downloadingConversations: 0,
          downloadingMessages: 0,
        ),
      );

      if (quarantinedRows.isEmpty) {
        return SyncResult.success(
          pulledCount: pulledCount,
          conflictCount: conflictCount,
        );
      }
      AppLogger.instance.event(
        LogEvents.syncPullDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'reason': LogValue.token('unapplied_rows'),
          'count': LogValue.count(quarantinedRows.length),
        },
      );
      return SyncResult.partial(
        quarantined: quarantinedRows,
        pulledCount: pulledCount,
        conflictCount: conflictCount,
      );
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncPullDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'reason': LogValue.token('exception'),
        },
        error: e,
      );
      return SyncResult.failure(
        'Pull failed: ${SyncLog.errorSummary(e)}',
        cause: e,
      );
    }
  }
}

/// Orphan repair is kept separate from local row apply.
extension PullPipelineOrphanCleanup on PullPipeline {
  Future<void> cleanupOrphans() => _orphanCleanup.cleanupOrphans();
}
