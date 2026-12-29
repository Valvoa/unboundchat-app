// SPDX-License-Identifier: MIT
import '../../domain/conversation_read_boundary.dart';
import '../../../../core/database/conversation_read_cursor_store.dart';
import '../../../../core/database/conversation_preferences_store.dart';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show listEquals;

import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/database/cascade_delete.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/local_file_cleanup.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/sync/sync_queue_manager.dart';
import '../../../../services/sync/sync_service.dart';
import '../../../../services/sync/sync_generation_reconciliation.dart';
import '../../../workspace/data/workspace_storage_paths.dart';
import '../../domain/conversation_activity.dart';
import '../../domain/conversation_commands.dart';
import '../../domain/conversation_icon_choice.dart';
import '../../domain/repositories/conversation_repository.dart';
import '../conversation_activity_sql.dart';
import '../conversation_list_visibility_sql.dart';
import 'conversation_file_cleanup.dart';

/// Drift-backed implementation of [ConversationRepository].
///
/// Owns the `Conversations` table CRUD path. Mutations push entries to
/// the [SyncQueueManager] when one is wired in, so changes flow into the
/// push pipeline described in `docs/sync_protocol.md`. The optional
/// [SyncService] reference is used only to flag a foreground sync after
/// user-driven edits.
///
/// Both sync parameters are nullable so the repository remains usable in
/// tests and isolate contexts where sync is intentionally disabled.
class ConversationRepositoryImpl
    implements
        ConversationRepository,
        LocalFirstReadMarker,
        ExactConversationReadRepository,
        LocalBookmarkWriter {
  final AppDatabase _db;
  final SyncQueueManager? _syncQueueManager;
  final SyncService? _syncService;
  final Future<WorkspaceStoragePaths> Function()? _workspaceStorage;

  ConversationRepositoryImpl(
    this._db, [
    this._syncQueueManager,
    this._syncService,
    this._workspaceStorage,
  ]);

  @override
  Future<Conversation> createConversation({
    required String title,
    String? modelId,
    String? providerId,
    int? projectId,
    bool isAgentic = false,
  }) async {
    final id = await _db
        .into(_db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: title,
            modelId: Value(modelId),
            providerId: Value(providerId),
            projectId: Value(projectId),
            isAgentic: Value(isAgentic),
          ),
        );

    final row = await (_db.select(
      _db.conversations,
    )..where((t) => t.id.equals(id))).getSingle();

    return row;
  }

  @override
  Future<List<Conversation>> getAllConversations() async {
    final query = _db.select(_db.conversations)
      ..where((t) => t.isDeleted.equals(false)) // Filter out soft-deleted
      ..orderBy([
        // Bookmarked first
        (t) =>
            OrderingTerm(expression: t.isBookmarked, mode: OrderingMode.desc),
        // Then by most recently updated
        (t) => OrderingTerm(expression: t.updatedAt, mode: OrderingMode.desc),
      ]);

    return query.get();
  }

  @override
  Future<Conversation?> getConversation(int id) async {
    final query = _db.select(_db.conversations)..where((t) => t.id.equals(id));

    return query.getSingleOrNull();
  }

  @override
  Future<void> updateConversation(Conversation conversation) {
    return _db.transaction(() async {
      final current = await getConversation(conversation.id);
      if (current == null ||
          current.isDeleted ||
          current.kind != ConversationKind.local) {
        return;
      }

      final updated =
          await (_db.update(_db.conversations)
                ..where((t) => t.id.equals(conversation.id))
                ..where(
                  (t) => t.localRevision.equals(conversation.localRevision),
                ))
              .write(
                ConversationsCompanion(
                  title: Value(conversation.title),
                  isBookmarked: Value(conversation.isBookmarked),
                  modelId: Value(conversation.modelId),
                  providerId: Value(conversation.providerId),
                  projectId: Value(conversation.projectId),
                  agentSettings: Value(conversation.agentSettings),
                  isAgentic: Value(conversation.isAgentic),
                  updatedAt: Value(DateTime.now()),
                  pendingSync: const Value(true),
                  localRevision: Value(conversation.localRevision + 1),
                ),
              );
      if (updated != 1) {
        throw StateError(
          'Conversation ${conversation.id} changed during update',
        );
      }
      await _queueConversationForSync(conversation.id, current.syncId);
    });
  }

  @override
  Future<void> updateTitle(int id, String title) => _mutateConversation(
    id,
    (conversation) => ConversationsCompanion(
      title: Value(title),
      updatedAt: Value(DateTime.now()),
      pendingSync: const Value(true),
      localRevision: Value(conversation.localRevision + 1),
    ),
  );

  Future<void> _mutateConversation(
    int id,
    ConversationsCompanion? Function(Conversation current) createMutation, {
    bool requireEditable = false,
  }) {
    return _db.transaction(() async {
      final current = await getConversation(id);
      if (current == null ||
          current.isDeleted ||
          current.kind != ConversationKind.local) {
        if (requireEditable) {
          throw StateError('Conversation is no longer editable');
        }
        return;
      }
      final mutation = createMutation(current);
      if (mutation == null) return;
      final updated =
          await (_db.update(_db.conversations)
                ..where((t) => t.id.equals(id))
                ..where((t) => t.localRevision.equals(current.localRevision)))
              .write(mutation);
      if (updated != 1) {
        throw StateError('Conversation $id changed during update');
      }
      await _queueConversationForSync(id, current.syncId);
    });
  }

  /// Helper method to queue conversation for sync
  Future<void> _queueConversationForSync(int id, String? syncId) async {
    if (_syncQueueManager != null) {
      await _syncQueueManager.enqueue(
        entityType: 'conversation',
        entityId: id,
        syncId: syncId,
        operation: syncId != null ? SyncOperation.update : SyncOperation.create,
        skipIfExists: true,
      );
    }
  }

  @override
  Future<void> updateTitleAndEmoji(int id, String title, String? emoji) =>
      _mutateConversation(
        id,
        (conversation) => ConversationsCompanion(
          title: Value(title),
          emoji: Value(
            ConversationIconChoice.applyAutomatic(conversation.emoji, emoji),
          ),
          updatedAt: Value(DateTime.now()),
          pendingSync: const Value(true),
          localRevision: Value(conversation.localRevision + 1),
        ),
      );

  @override
  Future<void> updateIcon(int id, String? icon) => _mutateConversation(id, (
    conversation,
  ) {
    final next = icon == null
        ? ConversationIconChoice.automaticIcon(conversation.emoji)
        : ConversationIconChoice.chooseManual(icon, conversation.emoji);
    if (next == conversation.emoji) return null;
    // Cosmetic metadata syncs by revision without moving the chat in Recent.
    return ConversationsCompanion(
      emoji: Value(next),
      pendingSync: const Value(true),
      localRevision: Value(conversation.localRevision + 1),
    );
  }, requireEditable: true);

  @override
  Future<void> toggleBookmark(int id) => _db.transaction(() async {
    await _mutateConversation(
      id,
      (conversation) => ConversationsCompanion(
        isBookmarked: Value(!conversation.isBookmarked),
        pendingSync: const Value(true),
        localRevision: Value(conversation.localRevision + 1),
      ),
    );
    final conversation = await getConversation(id);
    if (conversation == null ||
        conversation.kind != ConversationKind.local ||
        conversation.isDeleted) {
      return;
    }
    await ConversationPreferencesStore(
      _db,
    ).setBookmarked(id, conversation.isBookmarked);
  });

  @override
  Future<void> setBookmarked(int id, bool bookmarked) async {
    final timer = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.syncPreferenceEditStarted,
      fields: {
        'entityKind': LogValue.token('conversation_bookmark'),
        'rowRef': LogValue.ref(LogRef.rowId(id)),
        'bookmarked': LogValue.flag(bookmarked),
      },
    );
    try {
      await _db.transaction(() async {
        final current = await getConversation(id);
        if (current == null ||
            current.isDeleted ||
            current.kind != ConversationKind.local ||
            current.isBookmarked == bookmarked) {
          return;
        }
        await _mutateConversation(
          id,
          (conversation) => ConversationsCompanion(
            isBookmarked: Value(bookmarked),
            pendingSync: const Value(true),
            localRevision: Value(conversation.localRevision + 1),
          ),
        );
        await ConversationPreferencesStore(_db).setBookmarked(id, bookmarked);
      });
      AppLogger.instance.event(
        LogEvents.syncPreferenceEditOk,
        fields: {
          'entityKind': LogValue.token('conversation_bookmark'),
          'rowRef': LogValue.ref(LogRef.rowId(id)),
          'duration': LogValue.elapsed(timer.elapsed),
        },
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncPreferenceEditFailed,
        fields: {
          'entityKind': LogValue.token('conversation_bookmark'),
          'rowRef': LogValue.ref(LogRef.rowId(id)),
          'errorCode': LogValue.errorCode(AppErrorCode.syncPreferenceFailed),
          'errorRuntimeType': LogValue.errorType(error),
          'duration': LogValue.elapsed(timer.elapsed),
        },
      );
      rethrow;
    }
  }

  @override
  Future<void> updateLastModel(int id, String modelId, String providerId) =>
      _mutateConversation(
        id,
        (conversation) => ConversationsCompanion(
          modelId: Value(modelId),
          providerId: Value(providerId),
          updatedAt: Value(DateTime.now()),
          pendingSync: const Value(true),
          localRevision: Value(conversation.localRevision + 1),
        ),
      );

  @override
  Future<void> updateSystemPrompt(int id, int? systemPromptId) =>
      _mutateConversation(
        id,
        (conversation) => ConversationsCompanion(
          systemPromptId: Value(systemPromptId),
          updatedAt: Value(DateTime.now()),
          pendingSync: const Value(true),
          localRevision: Value(conversation.localRevision + 1),
        ),
      );

  @override
  Future<void> updateAgentSettings(int id, String? agentSettings) =>
      _mutateConversation(
        id,
        (conversation) => ConversationsCompanion(
          agentSettings: Value(agentSettings),
          updatedAt: Value(DateTime.now()),
          pendingSync: const Value(true),
          localRevision: Value(conversation.localRevision + 1),
        ),
      );

  @override
  Future<void> updateAgenticMode(int id, bool isAgentic) => _mutateConversation(
    id,
    (conversation) => conversation.isAgentic == isAgentic
        ? null
        : ConversationsCompanion(
            isAgentic: Value(isAgentic),
            updatedAt: Value(DateTime.now()),
            pendingSync: const Value(true),
            localRevision: Value(conversation.localRevision + 1),
          ),
  );

  @override
  Future<void> deleteConversation(int id) async {
    await _deleteConversationOwned(id);
  }

  void _requireCleanupCurrent(bool Function()? current) {
    if (current != null && !current()) {
      throw StateError('Retention cleanup authority changed');
    }
  }

  Future<bool> _deleteConversationOwned(
    int id, {
    DateTime? olderThan,
    bool excludeBookmarked = true,
    bool Function()? cleanupIsCurrent,
  }) async {
    final result = await _db.transaction(() async {
      final conversation = await getConversation(id);
      _requireCleanupCurrent(cleanupIsCurrent);
      if (conversation == null ||
          conversation.isDeleted ||
          conversation.kind != ConversationKind.local) {
        return false;
      }
      if (olderThan != null &&
          ((excludeBookmarked && conversation.isBookmarked) ||
              !await _isInactive(conversation, olderThan))) {
        return false;
      }
      _requireCleanupCurrent(cleanupIsCurrent);
      final bool deleted;
      if (_syncQueueManager == null) {
        await purgeDeletedConversation(id);
        deleted = true;
      } else {
        deleted = await _deleteConversationForSync(id);
      }
      // Roll back every tombstone/queue effect if authority changed at any
      // awaited database step. Owned byte cleanup begins only after commit.
      _requireCleanupCurrent(cleanupIsCurrent);
      return deleted;
    });
    if (result) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeCronFireCancelled,
        fields: {
          'conversationId': LogValue.ref(LogRef.rowId(id)),
          'phase': LogValue.token('conversation_delete'),
          'reason': LogValue.token('conversation_deleted'),
        },
      );
      _scheduleFileCleanup();
    }
    return result;
  }

  /// Joins native retirement for lifecycle owners and callers verifying bytes.
  /// User-visible deletion completes at SQL commit instead.
  Future<void> get fileCleanupSettled => ConversationFileCleanup(_db).settled;

  void _scheduleFileCleanup() {
    // Releasing a savepoint is not a commit. Startup/sync retry the durable
    // ledgers if an enclosing transaction owns this deletion.
    if (_db.isInsideTransaction) return;
    ConversationFileCleanup(_db).schedule(
      attachments: () => reclaimLocalFileCleanupIntents(_db),
      workspace: _reclaimWorkspaceFiles,
    );
  }

  Future<void> _reclaimWorkspaceFiles() async {
    final capture = _workspaceStorage;
    // Direct/isolate repositories can record debt without native authority.
    // Startup and each workspace sync pass retry the same durable ledger.
    if (capture == null ||
        (await (_db.select(
          _db.runtimeV2FileCleanupIntents,
        )..limit(1)).get()).isEmpty) {
      return;
    }
    await deleteRetiredWorkspaceCleanupIntents(
      _db,
      storage: await capture(),
      requireCurrent: () {},
    );
  }

  Future<bool> _deleteConversationForSync(int id) async {
    final conversation = await getConversation(id);
    if (conversation == null ||
        conversation.isDeleted ||
        conversation.kind != ConversationKind.local) {
      return false;
    }
    final queueManager = _syncQueueManager!;
    // The person's delete, retention cleanup and delete-all are never refused
    // for a missing remote id; pull binds or retires the held delete.
    final deletePlan = await queueManager.prepareDeleteForEntity(
      entityType: 'conversation',
      entityId: id,
      localSyncId: conversation.syncId,
      holdUnidentifiedDelete: true,
    );
    if (!deletePlan.hardDelete &&
        !await _tombstoneConversationForSync(conversation, deletePlan.syncId)) {
      return true;
    }
    final toolDataRecords = await (_db.select(
      _db.toolData,
    )..where((t) => t.conversationId.equals(id))).get();
    final messages = await (_db.select(
      _db.messages,
    )..where((t) => t.conversationId.equals(id))).get();
    final agentMemories = await (_db.select(
      _db.agentMemories,
    )..where((t) => t.conversationId.equals(id))).get();
    for (final record in toolDataRecords) {
      await queueManager.removeForEntity(
        entityType: 'tool_data',
        entityId: record.id,
      );
    }
    for (final message in messages) {
      await queueManager.removeForEntity(
        entityType: 'message',
        entityId: message.id,
      );
    }
    for (final memory in agentMemories) {
      await queueManager.removeForEntity(
        entityType: 'agent_memory',
        entityId: memory.id,
      );
    }
    if (deletePlan.hardDelete) {
      await purgeDeletedConversation(id);
      return true;
    }

    await (_db.update(
      _db.toolData,
    )..where((t) => t.conversationId.equals(id))).write(
      const ToolDataCompanion(
        isDeleted: Value(true),
        pendingSync: Value(false),
      ),
    );
    await (_db.update(
      _db.messages,
    )..where((t) => t.conversationId.equals(id))).write(
      const MessagesCompanion(
        isDeleted: Value(true),
        uiBlockState: Value(null),
        pendingSync: Value(false),
      ),
    );
    await (_db.update(
      _db.agentMemories,
    )..where((t) => t.conversationId.equals(id))).write(
      const AgentMemoriesCompanion(
        isDeleted: Value(true),
        pendingSync: Value(false),
      ),
    );
    // Retain the tombstone and occurrence ledger, but retire execution
    // authority in this same transaction, even when cloud sync is offline.
    await (_db.update(
      _db.agentScheduleJobs,
    )..where((job) => job.conversationId.equals(id))).write(
      AgentScheduleJobsCompanion(
        conversationId: const Value(null),
        paused: const Value(true),
        pausedReason: const Value('conversation_deleted'),
        updatedAt: Value(DateTime.now()),
      ),
    );
    await _db.deleteConversationWorkspaceFiles(id);
    await _db.retireMessageAttachments(messages.map((m) => m.id).toList());
    await queueManager.enqueueConversation(
      conversationId: id,
      syncId: deletePlan.syncId,
      operation: SyncOperation.delete,
      holdUnidentifiedDelete: true,
    );
    return true;
  }

  // Returns false if another delete already wrote the tombstone.
  Future<bool> _tombstoneConversationForSync(
    Conversation conversation,
    String? syncId,
  ) async {
    final updated =
        await (_db.update(_db.conversations)
              ..where((t) => t.id.equals(conversation.id))
              ..where(
                (t) => t.localRevision.equals(conversation.localRevision),
              ))
            .write(
              ConversationsCompanion(
                syncId: Value(syncId),
                isDeleted: const Value(true),
                pendingSync: const Value(true),
                localRevision: Value(conversation.localRevision + 1),
              ),
            );
    if (updated == 1) return true;
    final current = await getConversation(conversation.id);
    if (current?.isDeleted == true) return false;
    final error = ConversationDeleteRevisionConflict(
      expectedRevision: conversation.localRevision,
      actualRevision: current?.localRevision,
      affectedRows: updated,
    );
    AppLogger.instance.event(
      LogEvents.chatConversationDeleteFailed,
      error: error,
    );
    throw error;
  }

  @override
  Future<void> deleteAllConversations() async {
    if (_syncQueueManager == null) {
      await _db.transaction(() async {
        final localConversations = _db.select(_db.conversations)
          ..where(
            (conversation) =>
                conversation.kind.equalsValue(ConversationKind.local),
          );
        final conversationIds = await localConversations
            .map((conversation) => conversation.id)
            .get();
        for (final conversationId in conversationIds) {
          await _db.deleteConversationChildrenCascade(conversationId);
        }
        await _db.delete(_db.projectFileRevisions).go();
        await _db.delete(_db.projectFiles).go();
        await (_db.delete(_db.conversations)..where(
              (conversation) =>
                  conversation.kind.equalsValue(ConversationKind.local),
            ))
            .go();
      });
      _scheduleFileCleanup();
      return;
    }

    AppLogger.instance.event(LogEvents.chatConversationSyncDeleteStarted);
    final deleted = await _db.transaction(() async {
      final conversations =
          await (_db.select(_db.conversations)
                ..where((t) => t.isDeleted.equals(false))
                ..where((t) => t.kind.equalsValue(ConversationKind.local)))
              .get();
      var count = 0;
      for (final conversation in conversations) {
        if (await _deleteConversationForSync(conversation.id)) count++;
      }
      return count;
    });
    AppLogger.instance.event(
      LogEvents.chatConversationSyncDeleteOk,
      fields: {'conversationCount': LogValue.count(deleted)},
    );
    _scheduleFileCleanup();
  }

  @override
  Future<void> wipeAllLocalData() async {
    AppLogger.instance.event(
      LogEvents.chatLocalDataWipeStarted,
      fields: {'phase': LogValue.token('account_delete')},
    );

    // Run inside a transaction so a failure mid-wipe doesn't leave a
    // half-deleted database that subsequent sign-ins inherit.
    await _db.transaction(() async {
      // The database enables foreign keys on every connection, so remove or
      // detach conversation children before deleting their parents.
      await _db.clearPrivateAgentTraces();
      final conversationIds = await _db
          .select(_db.conversations)
          .map((conversation) => conversation.id)
          .get();
      for (final conversationId in conversationIds) {
        await _db.deleteConversationChildrenCascade(conversationId);
      }
      await _db.delete(_db.conversations).go();
      await _db.delete(_db.hermesGatewayAccounts).go();
      await _db.delete(_db.folders).go();
      // Legacy vault pointers remain FK children even after tombstoning.
      await _db.delete(_db.projectFileRevisions).go();
      await _db.delete(_db.projectFiles).go();
      await _db.delete(_db.projects).go();
      await _db.delete(_db.syncQueue).go();
      await _db.delete(_db.syncState).go();
      await _db.delete(_db.systemPrompts).go();
      await _db.delete(_db.costEvents).go();
      await _db.delete(_db.subscriptionCache).go();
    });

    AppLogger.instance.event(
      LogEvents.chatLocalDataWipeOk,
      fields: {'phase': LogValue.token('account_delete')},
    );
  }

  /// Every list is one statement ordered by [ConversationActivity], newest
  /// first, so renaming or re-filing a chat never moves it.
  ///
  /// The list reads `messages` for the order, so a streaming reply re-runs
  /// it; equal results are dropped so rows rebuild only on a change.
  Stream<List<Conversation>> _watchByActivity({
    String filter = '',
    List<Variable<Object>> variables = const [],
    bool bookmarkedFirst = false,
  }) {
    final order = [
      if (bookmarkedFirst) 'c.is_bookmarked DESC',
      'activity_at DESC',
      'c.id DESC',
    ].join(', ');
    return _db
        .customSelect(
          'SELECT c.*, $conversationActivitySql AS activity_at '
          'FROM conversations c WHERE c.is_deleted = 0$filter '
          'ORDER BY $order',
          variables: variables,
          readsFrom: {_db.conversations, _db.messages},
        )
        .watch()
        .map(
          (rows) => [for (final row in rows) _db.conversations.map(row.data)],
        )
        .distinct(listEquals);
  }

  /// The chat list and the desktop sidebar. Bookmarks are not lifted: they
  /// have their own Favorites filter.
  @override
  Stream<List<Conversation>> watchAllConversations() => _watchByActivity();

  @override
  Stream<List<Conversation>> watchBookmarkedConversations() =>
      _watchByActivity(filter: ' AND c.is_bookmarked = 1');

  @override
  Future<List<Conversation>> searchConversations(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return [];

    final searchQuery = _db.select(_db.conversations)
      ..where((t) => t.isDeleted.equals(false)) // Filter out soft-deleted
      ..orderBy([
        (t) => OrderingTerm(expression: t.updatedAt, mode: OrderingMode.desc),
      ]);

    final conversations = await searchQuery.get();
    final normalizedQuery = trimmed.toLowerCase();
    return conversations
        .where(
          (conversation) =>
              conversation.title.toLowerCase().contains(normalizedQuery),
        )
        .toList();
  }

  @override
  Future<void> updateFolder(int id, int? folderId) => _mutateConversation(
    id,
    (conversation) => ConversationsCompanion(
      folderId: Value(folderId),
      updatedAt: Value(DateTime.now()),
      pendingSync: const Value(true),
      localRevision: Value(conversation.localRevision + 1),
    ),
  );

  @override
  Future<void> updateProject(int id, int? projectId) => _mutateConversation(
    id,
    (conversation) => ConversationsCompanion(
      projectId: Value(projectId),
      updatedAt: Value(DateTime.now()),
      pendingSync: const Value(true),
      localRevision: Value(conversation.localRevision + 1),
    ),
  );

  @override
  Stream<List<Conversation>> watchConversationsByFolder(int folderId) =>
      _watchByActivity(
        filter: ' AND c.folder_id = ?',
        variables: [Variable<int>(folderId)],
        bookmarkedFirst: true,
      );

  /// A project's chat tab keeps its bookmarks pinned on top.
  @override
  Stream<List<Conversation>> watchConversationsByProject(
    int projectId, {
    bool hideEmptyAgentChats = false,
  }) => _watchByActivity(
    filter:
        ' AND c.project_id = ?'
        '${hideEmptyAgentChats ? ' AND $visibleConversationSql' : ''}',
    variables: [Variable<int>(projectId)],
    bookmarkedFirst: true,
  );

  @override
  Stream<List<Conversation>> watchConversationsWithoutFolder() =>
      _watchByActivity(
        filter: ' AND c.folder_id IS NULL',
        bookmarkedFirst: true,
      );

  @override
  Future<int> deleteInactiveConversations({
    required DateTime olderThan,
    bool excludeBookmarked = true,
    bool Function()? cleanupIsCurrent,
  }) async {
    _requireCleanupCurrent(cleanupIsCurrent);
    final candidates = await _findInactiveConversations(
      olderThan: olderThan,
      excludeBookmarked: excludeBookmarked,
    );
    _requireCleanupCurrent(cleanupIsCurrent);
    int deletedCount = 0;
    for (final conversation in candidates) {
      if (await _deleteConversationOwned(
        conversation.id,
        olderThan: olderThan,
        excludeBookmarked: excludeBookmarked,
        cleanupIsCurrent: cleanupIsCurrent,
      )) {
        deletedCount++;
      }
    }
    return deletedCount;
  }

  @override
  Future<int> countInactiveConversations({
    required DateTime olderThan,
    bool excludeBookmarked = true,
  }) async {
    final candidates = await _findInactiveConversations(
      olderThan: olderThan,
      excludeBookmarked: excludeBookmarked,
    );
    return candidates.length;
  }

  /// Find conversations that are inactive: either have no messages and were
  /// created before the cutoff, or their most recent message is older than
  /// the cutoff.
  Future<List<Conversation>> _findInactiveConversations({
    required DateTime olderThan,
    bool excludeBookmarked = true,
  }) async {
    // Get all non-deleted conversations
    var query = _db.select(_db.conversations)
      ..where((t) => t.isDeleted.equals(false))
      ..where((t) => t.kind.equalsValue(ConversationKind.local));

    if (excludeBookmarked) {
      query = query..where((t) => t.isBookmarked.equals(false));
    }

    final allCandidates = await query.get();

    final inactive = <Conversation>[];
    for (final conversation in allCandidates) {
      if (await _isInactive(conversation, olderThan)) {
        inactive.add(conversation);
      }
    }
    return inactive;
  }

  Future<bool> _isInactive(
    Conversation conversation,
    DateTime olderThan,
  ) async {
    final latest = _db.selectOnly(_db.messages)
      ..where(_db.messages.conversationId.equals(conversation.id))
      ..where(_db.messages.isDeleted.equals(false))
      ..addColumns([_db.messages.createdAt])
      ..orderBy([OrderingTerm.desc(_db.messages.createdAt)])
      ..limit(1);
    final result = await latest.getSingleOrNull();
    final activity =
        result?.read(_db.messages.createdAt) ?? conversation.createdAt;
    return activity.isBefore(olderThan);
  }

  /// Advances the local watermark before awaiting the cloud merge, so a slow
  /// or failed merge can never leave the chat unread on this device.
  @override
  Future<void> markAsRead(int id, {DateTime? readThrough}) async {
    final readAt = await _advanceLocalReadWatermark(id, readThrough);
    final syncService = _readStatusSync;
    if (readAt == null || syncService == null) return;
    await syncService.syncLastReadAt(id, readAt: readAt);
  }

  @override
  Future<void> markReadLocalFirst(int id, {DateTime? readThrough}) async {
    final readAt = await _advanceLocalReadWatermark(id, readThrough);
    // A signed-in partition whose sync is not ready yet (still unlocking, or
    // its session still loading) hands the marker over too: the merge keeps
    // it for the first sync cycle that reaches the server. A guest has no
    // cloud copy to merge into.
    final syncService =
        _readStatusSync ??
        (_db.localDataIdentity.isAuthenticated ? _syncService : null);
    if (readAt == null || syncService == null) return;
    // The merge waits for a running sync cycle, then reads and writes the
    // server copy. It may outlive the open chat; a merge that does not land
    // is retried after the next successful sync cycle.
    runDetachedAction(
      event: LogEvents.syncReadStatusDegraded,
      within: InteractionBudgets.longOperation,
      fields: {'rowRef': LogValue.ref(LogRef.rowId(id))},
      action: () => syncService.syncLastReadAt(id, readAt: readAt),
    );
  }

  @override
  Future<void> markReadExact(
    int conversationId,
    ConversationReadBoundary boundary,
    DateTime legacyReadThrough,
  ) async {
    final readAt = await _advanceLocalReadWatermark(
      conversationId,
      legacyReadThrough,
      boundary: boundary,
    );
    final syncService = _readStatusSync;
    if (readAt == null || syncService == null) return;
    runDetachedAction(
      event: LogEvents.syncReadStatusDegraded,
      within: InteractionBudgets.longOperation,
      fields: {'rowRef': LogValue.ref(LogRef.rowId(conversationId))},
      action: () => syncService.syncLastReadAt(conversationId, readAt: readAt),
    );
  }

  /// Writes the read marker on this device, never moving it backwards.
  ///
  /// Returns the marker to propagate, or null when there is nothing to do.
  /// The guarded UPDATE is atomic, and a pull applies `lastReadAt` inside its
  /// own transaction, so neither can regress the other's newer value.
  Future<DateTime?> _advanceLocalReadWatermark(
    int id,
    DateTime? readThrough, {
    ConversationReadBoundary? boundary,
  }) async {
    final readAt = readThrough ?? DateTime.now();
    final conversation = await getConversation(id);
    if (conversation == null ||
        conversation.isDeleted ||
        conversation.kind != ConversationKind.local) {
      return null;
    }
    if (boundary != null) {
      await ConversationReadCursorStore(
        _db,
      ).advance(id, readAt, boundary: boundary);
    }
    if (conversation.lastReadAt != null &&
        !readAt.isAfter(conversation.lastReadAt!)) {
      return null;
    }
    await (_db.update(_db.conversations)..where(
          (t) =>
              t.id.equals(id) &
              (t.lastReadAt.isNull() | t.lastReadAt.isSmallerThanValue(readAt)),
        ))
        .write(ConversationsCompanion(lastReadAt: Value(readAt)));
    return readAt;
  }

  /// A guest or unconfirmed session has no cloud copy to merge into; its
  /// ownership check would otherwise fail a mark that already succeeded.
  SyncService? get _readStatusSync {
    final syncService = _syncService;
    return syncService != null && syncService.isReady ? syncService : null;
  }

  /// Hard-delete a soft-deleted conversation after sync completes
  /// This is called by SyncService after successfully pushing a delete operation
  Future<void> purgeDeletedConversation(int id) async {
    final conversation = await getConversation(id);
    if (conversation == null || conversation.kind != ConversationKind.local) {
      return;
    }
    AppLogger.instance.event(
      LogEvents.chatConversationPurgeTrace,
      fields: {'conversationId': LogValue.ref(LogRef.rowId(id))},
    );

    await _db.deleteConversationChildrenCascade(id);

    await (_db.delete(
      _db.agentMemories,
    )..where((t) => t.conversationId.equals(id))).go();

    // Delete the conversation
    await (_db.delete(_db.conversations)..where((t) => t.id.equals(id))).go();
  }

  /// Hard-delete a soft-deleted message after sync completes
  Future<void> purgeDeletedMessage(int id) async {
    AppLogger.instance.event(
      LogEvents.chatMessagePurgeTrace,
      fields: {'messageId': LogValue.ref(LogRef.rowId(id))},
    );

    await _db.deleteMessageCascade(id);
  }

  /// Count all non-deleted conversations
  @override
  Future<int> countConversations() async {
    final result =
        await (_db.select(_db.conversations)..where(
              (t) =>
                  t.isDeleted.equals(false) &
                  t.kind.equalsValue(ConversationKind.local),
            ))
            .get();
    return result.length;
  }

  /// Count conversations that have been synced (have a syncId)
  /// This helps detect if sync was previously set up on this device
  @override
  Future<int> countSyncedConversations() async {
    final result =
        await (_db.select(_db.conversations)
              ..where((t) => t.syncId.isNotNull())
              ..where(
                (t) =>
                    t.isDeleted.equals(false) &
                    t.kind.equalsValue(ConversationKind.local),
              ))
            .get();
    return result.length;
  }

  /// Hard-wipe cloud-owned conversation data for the "cloud wins" strategy.
  /// Local-only transports such as Hermes survive because no cloud-chat copy
  /// exists from which to restore them. Nothing here is queued for sync.
  @override
  Future<void> hardWipeAllLocalData() async {
    AppLogger.instance.event(
      LogEvents.chatLocalDataWipeStarted,
      fields: {'phase': LogValue.token('cloud_replace')},
    );

    await _db.transaction(() async {
      await _db.deleteCloudConversationDataPreservingHermes();
      // Project vaults are deliberately NOT wiped. They are local + backup
      // only, so no cloud copy exists from which to restore them.

      // Start the replacement from an empty cloud mutation queue.
      await _db.delete(_db.syncQueue).go();
    });

    AppLogger.instance.event(
      LogEvents.chatLocalDataWipeOk,
      fields: {'phase': LogValue.token('cloud_replace')},
    );
  }
}
