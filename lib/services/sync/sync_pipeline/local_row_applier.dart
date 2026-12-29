// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../core/database/conversation_preferences_store.dart';
import '../../../core/database/database.dart';
import '../../../core/database/tables.dart' hide SyncState;
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sync_conflict_handler.dart';
import '../sync_log.dart';
import '../queue/held_conversation_deletes.dart';
import '../sync_queue_manager.dart';
import '../sync_service.dart' show SyncReasonException, SyncStatusReason;
import 'pull_pipeline_context.dart';

/// Maps incoming rows to local Drift writes using the cycle's shared context.
class LocalRowApplier {
  LocalRowApplier(this._context);

  final PullContext _context;
  AppDatabase get _db => _context.db;
  SyncQueueManager get _queueManager => _context.queueManager;

  String _conflictTitle(String title) {
    const prefix = SyncConflictHandler.conflictPrefix;
    return title.startsWith(prefix) ? title : '$prefix $title';
  }

  String _conflictContent(String content) {
    const prefix = SyncConflictHandler.conflictPrefix;
    return content.startsWith(prefix) ? content : '$prefix\n\n$content';
  }

  /// Personas are linked by name, which is not unique. More than one live
  /// match is left unlinked rather than guessing (or throwing mid-apply).
  Future<List<int>> _livePromptIdsNamed(String name) async {
    final rows =
        await (_db.select(_db.systemPrompts)
              ..where((p) => p.name.equals(name) & p.isDeleted.equals(false))
              ..limit(2))
            .get();
    return [for (final row in rows) row.id];
  }

  /// A sent sync id is authoritative: unknown identities defer application,
  /// while tombstones clear the link. Neither falls back to a name another
  /// persona may share. Only older clients without a sync id match by name.
  Future<({int? id, String by, String? reason})> _resolvePromptLink({
    required String? syncId,
    required String? name,
  }) async {
    if (syncId != null) {
      final prompt = await (_db.select(
        _db.systemPrompts,
      )..where((p) => p.syncId.equals(syncId))).getSingleOrNull();
      return (
        id: prompt == null || prompt.isDeleted ? null : prompt.id,
        by: 'sync_id',
        reason: prompt == null
            ? 'parent_missing'
            : prompt.isDeleted
            ? 'parent_deleted'
            : null,
      );
    }
    final candidates = await _livePromptIdsNamed(name!);
    return (
      id: candidates.length == 1 ? candidates.single : null,
      by: 'name',
      reason: candidates.isEmpty
          ? 'parent_missing'
          : candidates.length > 1
          ? 'parent_ambiguous'
          : null,
    );
  }

  bool _sameRemoteInstant(Object? raw, DateTime? local) {
    if (raw == null || local == null) return raw == null && local == null;
    if (raw is! String) return false;
    final remote = DateTime.tryParse(raw);
    return remote != null &&
        remote.toUtc().microsecondsSinceEpoch ==
            local.toUtc().microsecondsSinceEpoch;
  }

  bool folderPayloadMatches(Folder local, Map<String, dynamic> remote) {
    return local.name == remote['name'] &&
        local.icon == remote['icon'] &&
        _sameRemoteInstant(remote['created_at'], local.createdAt) &&
        _sameRemoteInstant(remote['updated_at'], local.updatedAt);
  }

  Future<bool> conversationPayloadMatchesExceptRead(
    Conversation local,
    Map<String, dynamic> remote,
  ) async {
    String? folderSyncId;
    if (local.folderId != null) {
      final folder = await (_db.select(
        _db.folders,
      )..where((t) => t.id.equals(local.folderId!))).getSingleOrNull();
      folderSyncId = folder?.syncId;
    }

    // Mirror the push payload: a tombstoned persona is sent as no link.
    final prompt = await HeldConversationDeletes(_db).matchedPersona(local);
    // Compare identity, not the name, so a rename is not a payload change. A
    // null sync id is "no persona", never a persona that lacks an identity.
    final remotePromptSyncId = remote['system_prompt_sync_id'];
    final samePrompt = remote.containsKey('system_prompt_sync_id')
        ? prompt?.syncId == remotePromptSyncId &&
              (prompt == null || remotePromptSyncId != null)
        : prompt?.name == remote['system_prompt_name'];

    final hasPreference =
        local.syncId != null &&
        await ConversationPreferencesStore(
              _db,
            ).find(jsonEncode(['conversation', local.syncId])) !=
            null;
    return local.title == remote['title'] &&
        local.emoji == remote['emoji'] &&
        _sameRemoteInstant(remote['created_at'], local.createdAt) &&
        _sameRemoteInstant(remote['updated_at'], local.updatedAt) &&
        (hasPreference ||
            local.isBookmarked ==
                (remote['is_bookmarked'] as bool? ?? false)) &&
        local.modelId == remote['model_id'] &&
        local.providerId == remote['provider_id'] &&
        local.agentSettings == remote['agent_settings'] &&
        local.isAgentic == (remote['is_agentic'] as bool? ?? false) &&
        folderSyncId == remote['folder_sync_id'] &&
        samePrompt;
  }

  Value<DateTime?> newerConversationRead(
    Conversation local,
    Map<String, dynamic> remote,
  ) {
    final raw = remote['last_read_at'] as String?;
    final read = raw == null ? null : DateTime.tryParse(raw);
    return read != null &&
            (local.lastReadAt == null || read.isAfter(local.lastReadAt!))
        ? Value(read)
        : const Value.absent();
  }

  bool messagePayloadMatches(Message local, Map<String, dynamic> remote) {
    return local.content == (remote['content'] as String? ?? '') &&
        local.thinkingContent == remote['thinking_content'] &&
        local.role.name == remote['role'] &&
        local.status.name == remote['status'] &&
        _sameRemoteInstant(remote['created_at'], local.createdAt) &&
        local.modelId == remote['model_id'] &&
        local.tokenCount == remote['token_count'] &&
        local.promptTokens == remote['prompt_tokens'] &&
        local.completionTokens == remote['completion_tokens'] &&
        local.generationId == remote['generation_id'] &&
        local.cost == (remote['cost'] as num?)?.toDouble() &&
        local.webSearchUsed == (remote['web_search_used'] as bool? ?? false) &&
        local.searchCost == (remote['search_cost'] as num?)?.toDouble() &&
        local.toolCalls == remote['tool_calls'] &&
        local.toolCallId == remote['tool_call_id'] &&
        (!remote.containsKey('request_metadata') ||
            remote['request_metadata'] == null ||
            local.requestMetadata == remote['request_metadata']);
  }

  bool toolDataPayloadMatches(ToolDataData local, Map<String, dynamic> remote) {
    return local.category == remote['category'] &&
        local.data == remote['data'] &&
        local.tags == remote['tags'] &&
        _sameRemoteInstant(remote['created_at'], local.createdAt) &&
        _sameRemoteInstant(remote['updated_at'], local.updatedAt);
  }

  bool agentMemoryPayloadMatches(
    AgentMemory local,
    Map<String, dynamic> remote, {
    bool ignoreDeleteAudit = false,
  }) {
    return local.memoryUuid == remote['memory_uuid'] &&
        local.type.name == remote['type'] &&
        local.title == remote['title'] &&
        local.summary == remote['summary'] &&
        local.detailsJson == remote['details_json'] &&
        local.scope.name == remote['scope'] &&
        local.sourceKind.name == remote['source_kind'] &&
        local.sourceLabel == remote['source_label'] &&
        local.provenanceJson == remote['provenance_json'] &&
        local.confidence == (remote['confidence'] as num?)?.toDouble() &&
        local.confidenceReason == remote['confidence_reason'] &&
        local.isUserVisible == (remote['is_user_visible'] as bool? ?? true) &&
        local.includeInHydration ==
            (remote['include_in_hydration'] as bool? ?? true) &&
        local.status.name == remote['status'] &&
        _sameRemoteInstant(remote['created_at'], local.createdAt) &&
        local.createdBy == remote['created_by'] &&
        (ignoreDeleteAudit ||
            (_sameRemoteInstant(remote['updated_at'], local.updatedAt) &&
                _sameRemoteInstant(remote['deleted_at'], local.deletedAt) &&
                local.updatedBy == remote['updated_by'] &&
                local.deletedBy == remote['deleted_by']));
  }

  Future<bool> agentRunPayloadMatches(
    AgentRun local,
    Map<String, dynamic> remote,
  ) async {
    if (local.title != remote['title'] ||
        local.query != remote['query'] ||
        local.runType != remote['run_type'] ||
        local.status.name != remote['status'] ||
        local.resultMarkdown != remote['result_markdown'] ||
        local.errorMessage != remote['error_message'] ||
        local.metadata != remote['metadata'] ||
        !_sameRemoteInstant(remote['created_at'], local.createdAt) ||
        !_sameRemoteInstant(remote['updated_at'], local.updatedAt) ||
        !_sameRemoteInstant(remote['completed_at'], local.completedAt)) {
      return false;
    }

    final remoteSteps = remote['steps'];
    if (remoteSteps is! List) return false;
    final localSteps =
        await (_db.select(_db.agentRunSteps)
              ..where((step) => step.runId.equals(local.id))
              ..orderBy([(step) => OrderingTerm.asc(step.stepIndex)]))
            .get();
    if (localSteps.length != remoteSteps.length) return false;
    for (var index = 0; index < localSteps.length; index++) {
      final raw = remoteSteps[index];
      if (raw is! Map) return false;
      final step = localSteps[index];
      if (step.stepIndex != raw['step_index'] ||
          step.title != raw['title'] ||
          step.detail != raw['detail'] ||
          step.capability != raw['capability'] ||
          step.status.name != raw['status'] ||
          step.inputJson != raw['input_json'] ||
          step.outputJson != raw['output_json'] ||
          step.errorMessage != raw['error_message'] ||
          !_sameRemoteInstant(raw['started_at'], step.startedAt) ||
          !_sameRemoteInstant(raw['completed_at'], step.completedAt)) {
        return false;
      }
    }
    return true;
  }

  Future<T?> adoptAmbiguousCreate<T>({
    required String entityType,
    required String remoteSyncId,
    required int remoteRevision,
    required Future<T?> Function(int entityId) loadCandidate,
    required Future<bool> Function(T candidate) payloadMatches,
    required Future<int> Function(int entityId) bindLocalIdentity,
  }) async {
    final queued =
        await (_db.select(_db.syncQueue)
              ..where((t) => t.entityType.equals(entityType))
              ..where((t) => t.hasAttemptedWrite.equals(true))
              ..where((t) => t.syncId.isNull() | t.syncId.equals(remoteSyncId))
              ..orderBy([(t) => OrderingTerm.asc(t.id)]))
            .get();
    final matches = <({SyncQueueData queue, T local})>[];
    for (final queue in queued) {
      final local = await loadCandidate(queue.entityId);
      if (local == null) continue;
      if (queue.syncId == remoteSyncId || await payloadMatches(local)) {
        matches.add((queue: queue, local: local));
      }
    }

    if (matches.isEmpty) return null;
    if (matches.length != 1) {
      throw StateError(
        'Ambiguous legacy create acknowledgement for $entityType '
        '(${matches.length} local candidates)',
      );
    }

    final match = matches.single;
    _context.requireOwner();
    final boundLocally = await bindLocalIdentity(match.queue.entityId);
    if (boundLocally != 1) {
      throw StateError(
        'Local $entityType changed while binding a legacy create '
        'acknowledgement',
      );
    }
    _context.requireOwner();
    final boundQueue = await _queueManager.bindAmbiguousCreateAck(
      entityType: entityType,
      entityId: match.queue.entityId,
      syncId: remoteSyncId,
      acknowledgedRevision: remoteRevision,
    );
    if (!boundQueue) {
      throw StateError(
        'Queued $entityType changed while binding a legacy create '
        'acknowledgement',
      );
    }
    return loadCandidate(match.queue.entityId);
  }

  Future<AgentMemory?> bindAgentMemoryIdentityByUuid({
    required String syncId,
    required String memoryUuid,
    String? runId,
  }) async {
    final existing = await (_db.select(
      _db.agentMemories,
    )..where((t) => t.memoryUuid.equals(memoryUuid))).getSingleOrNull();
    if (existing == null) return null;
    if (existing.syncId != null && existing.syncId != syncId) {
      throw StateError(
        'Agent memory UUID is already bound to a different sync identity',
      );
    }
    if (existing.syncId == syncId) return existing;

    _context.requireOwner();
    final bound =
        await (_db.update(_db.agentMemories)
              ..where((t) => t.id.equals(existing.id))
              ..where((t) => t.syncId.isNull()))
            .write(AgentMemoriesCompanion(syncId: Value(syncId)));
    if (bound != 1) {
      throw StateError(
        'Agent memory changed while binding its stable UUID identity',
      );
    }
    AppLogger.instance.event(
      LogEvents.syncEntityApplyTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('agent_memory'),
        'phase': LogValue.token('identity_repair'),
        'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        'memoryRef': LogValue.ref(LogRef.uuid(memoryUuid)),
      },
    );
    return (_db.select(
      _db.agentMemories,
    )..where((t) => t.id.equals(existing.id))).getSingle();
  }

  Future<int> createFolderConflictCopy(Folder local) async {
    _context.requireOwner();
    final conflictId = await _db
        .into(_db.folders)
        .insert(
          local
              .toCompanion(true)
              .copyWith(
                id: const Value.absent(),
                name: Value(_conflictTitle(local.name)),
                syncId: const Value(null),
                syncedAt: const Value(null),
                localRevision: const Value(1),
                pendingSync: const Value(true),
                isDeleted: const Value(false),
              ),
        );
    _context.requireOwner();
    await _queueManager.enqueue(
      entityType: 'folder',
      entityId: conflictId,
      operation: SyncOperation.create,
    );
    return conflictId;
  }

  Future<int> createToolDataConflictCopy(ToolDataData local) async {
    _context.requireOwner();
    final conflictId = await _db
        .into(_db.toolData)
        .insert(
          local
              .toCompanion(true)
              .copyWith(
                id: const Value.absent(),
                category: Value(_conflictTitle(local.category)),
                syncId: const Value(null),
                localRevision: const Value(1),
                pendingSync: const Value(true),
                isDeleted: const Value(false),
              ),
        );
    _context.requireOwner();
    await _queueManager.enqueueToolData(
      toolDataId: conflictId,
      operation: SyncOperation.create,
    );
    return conflictId;
  }

  Future<int> createAgentMemoryConflictCopy(AgentMemory local) async {
    _context.requireOwner();
    final conflictId = await _db
        .into(_db.agentMemories)
        .insert(
          local
              .toCompanion(true)
              .copyWith(
                id: const Value.absent(),
                memoryUuid: Value(const Uuid().v4()),
                title: Value(_conflictTitle(local.title)),
                syncId: const Value(null),
                localRevision: const Value(1),
                pendingSync: const Value(true),
                isDeleted: const Value(false),
              ),
        );
    _context.requireOwner();
    await _queueManager.enqueueAgentMemory(
      agentMemoryId: conflictId,
      operation: SyncOperation.create,
    );
    return conflictId;
  }

  Future<int> createConversationConflictCopy(Conversation local) async {
    _context.requireOwner();
    final conflictId = await _db
        .into(_db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: _conflictTitle(local.title),
            emoji: Value(local.emoji),
            createdAt: Value(local.createdAt),
            updatedAt: Value(local.updatedAt),
            lastReadAt: Value(local.lastReadAt),
            isBookmarked: Value(local.isBookmarked),
            modelId: Value(local.modelId),
            providerId: Value(local.providerId),
            agentSettings: Value(
              SyncConflictHandler.markConflictMetadata(
                local.agentSettings,
                sourceLocalId: local.id,
                sourceSyncId: local.syncId,
              ),
            ),
            isAgentic: Value(local.isAgentic),
            systemPromptId: Value(local.systemPromptId),
            folderId: Value(local.folderId),
            projectId: Value(local.projectId),
            syncedAt: const Value(null),
            localRevision: const Value(1),
            pendingSync: const Value(true),
            isDeleted: const Value(false),
          ),
        );

    _context.requireOwner();
    await _queueManager.enqueueConversation(
      conversationId: conflictId,
      operation: SyncOperation.create,
    );

    final messages =
        await (_db.select(_db.messages)
              ..where((t) => t.conversationId.equals(local.id))
              ..where((t) => t.isDeleted.equals(false)))
            .get();
    for (final message in messages) {
      await _copyMessageForConflict(message, conflictId);
    }

    final toolDataRecords =
        await (_db.select(_db.toolData)
              ..where((t) => t.conversationId.equals(local.id))
              ..where((t) => t.isDeleted.equals(false)))
            .get();
    for (final toolData in toolDataRecords) {
      _context.requireOwner();
      final toolDataId = await _db
          .into(_db.toolData)
          .insert(
            ToolDataCompanion.insert(
              conversationId: conflictId,
              category: toolData.category,
              data: toolData.data,
              tags: Value(toolData.tags),
              createdAt: Value(toolData.createdAt),
              updatedAt: Value(toolData.updatedAt),
              localRevision: const Value(1),
              pendingSync: const Value(true),
              isDeleted: const Value(false),
            ),
          );
      _context.requireOwner();
      await _queueManager.enqueueToolData(
        toolDataId: toolDataId,
        operation: SyncOperation.create,
      );
    }
    final agentMemories =
        await (_db.select(_db.agentMemories)
              ..where((t) => t.conversationId.equals(local.id))
              ..where((t) => t.isDeleted.equals(false)))
            .get();
    for (final memory in agentMemories) {
      _context.requireOwner();
      final memoryId = await _db
          .into(_db.agentMemories)
          .insert(
            memory
                .toCompanion(true)
                .copyWith(
                  id: const Value.absent(),
                  memoryUuid: Value(const Uuid().v4()),
                  title: Value(_conflictTitle(memory.title)),
                  conversationId: Value(conflictId),
                  syncId: const Value(null),
                  localRevision: const Value(1),
                  pendingSync: const Value(true),
                  isDeleted: const Value(false),
                ),
          );
      _context.requireOwner();
      await _queueManager.enqueueAgentMemory(
        agentMemoryId: memoryId,
        operation: SyncOperation.create,
      );
    }

    AppLogger.instance.event(
      LogEvents.syncConflictCopyTrace,
      fields: {
        'entityType': LogValue.token('conversation'),
        'rowRef': LogValue.ref(LogRef.rowId(local.id)),
      },
    );
    return conflictId;
  }

  Future<int> createMessageConflictCopy(Message local) {
    return _copyMessageForConflict(
      local,
      local.conversationId,
      contentOverride: _conflictContent(local.content),
      markAsConflict: true,
    );
  }

  Future<int> _copyMessageForConflict(
    Message local,
    int targetConversationId, {
    String? contentOverride,
    bool markAsConflict = false,
  }) async {
    _context.requireOwner();
    final newMessageId = await _db
        .into(_db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: targetConversationId,
            content: contentOverride ?? local.content,
            thinkingContent: Value(local.thinkingContent),
            role: local.role,
            status: local.status,
            createdAt: Value(local.createdAt),
            modelId: Value(local.modelId),
            tokenCount: Value(local.tokenCount),
            promptTokens: Value(local.promptTokens),
            completionTokens: Value(local.completionTokens),
            generationId: Value(local.generationId),
            cost: Value(local.cost),
            webSearchUsed: Value(local.webSearchUsed),
            searchCost: Value(local.searchCost),
            requestMetadata: Value(
              markAsConflict
                  ? SyncConflictHandler.markConflictMetadata(
                      local.requestMetadata,
                      sourceLocalId: local.id,
                      sourceSyncId: local.syncId,
                    )
                  : local.requestMetadata,
            ),
            toolCalls: Value(local.toolCalls),
            toolCallId: Value(local.toolCallId),
            syncedAt: const Value(null),
            localRevision: const Value(1),
            pendingSync: const Value(true),
            isDeleted: const Value(false),
          ),
        );

    await _copyMessageChildrenForConflict(local.id, newMessageId);
    _context.requireOwner();
    await _queueManager.enqueueMessage(
      messageId: newMessageId,
      operation: SyncOperation.create,
    );
    AppLogger.instance.event(
      LogEvents.syncConflictCopyTrace,
      fields: {
        'entityType': LogValue.token('message'),
        'rowRef': LogValue.ref(LogRef.rowId(local.id)),
      },
    );
    return newMessageId;
  }

  Future<void> _copyMessageChildrenForConflict(
    int sourceMessageId,
    int targetMessageId,
  ) async {
    final attachments = await (_db.select(
      _db.attachments,
    )..where((t) => t.messageId.equals(sourceMessageId))).get();
    for (final attachment in attachments) {
      _context.requireOwner();
      await _db
          .into(_db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: targetMessageId,
              filePath: attachment.filePath,
              fileName: attachment.fileName,
              type: attachment.type,
              fileSize: attachment.fileSize,
              mimeType: Value(attachment.mimeType),
              thumbnailPath: Value(attachment.thumbnailPath),
              syncId: const Value(null),
            ),
          );
    }

    final citations = await (_db.select(
      _db.citations,
    )..where((t) => t.messageId.equals(sourceMessageId))).get();
    for (final citation in citations) {
      _context.requireOwner();
      await _db
          .into(_db.citations)
          .insert(
            CitationsCompanion.insert(
              messageId: targetMessageId,
              url: citation.url,
              title: Value(citation.title),
              snippet: Value(citation.snippet),
              startIndex: Value(citation.startIndex),
              endIndex: Value(citation.endIndex),
              citationIndex: Value(citation.citationIndex),
              createdAt: Value(citation.createdAt),
            ),
          );
    }

    final searchImages = await (_db.select(
      _db.searchImages,
    )..where((t) => t.messageId.equals(sourceMessageId))).get();
    for (final image in searchImages) {
      _context.requireOwner();
      await _db
          .into(_db.searchImages)
          .insert(
            SearchImagesCompanion.insert(
              messageId: targetMessageId,
              url: image.url,
              thumbnailUrl: Value(image.thumbnailUrl),
              title: Value(image.title),
              sourceUrl: Value(image.sourceUrl),
              sourceName: Value(image.sourceName),
              width: Value(image.width),
              height: Value(image.height),
              createdAt: Value(image.createdAt),
            ),
          );
    }
  }

  Future<void> _ensureLegacyBookmarkMirror(
    int id,
    String syncId,
    Map<String, dynamic> data,
    int revision,
  ) async {
    final legacy = data['is_bookmarked'] as bool? ?? false;
    final winner = await ConversationPreferencesStore(
      _db,
    ).bookmarkFor(syncId, legacy);
    _context.requireOwner();
    if (winner == legacy) return;
    await _db.transaction(() async {
      _context.requireOwner();
      await (_db.update(
        _db.conversations,
      )..where((t) => t.id.equals(id))).write(
        ConversationsCompanion(
          isBookmarked: Value(winner),
          localRevision: Value(revision + 1),
          pendingSync: const Value(true),
        ),
      );
      await _queueManager.enqueue(
        entityType: 'conversation',
        entityId: id,
        syncId: syncId,
        operation: SyncOperation.update,
        requireAuthority: _context.requireOwner,
      );
      _context.requireOwner();
    });
    AppLogger.instance.event(
      LogEvents.syncPreferenceApplyOk,
      fields: {
        'count': LogValue.count(1),
        'code': LogValue.token('legacy_mirror_queued'),
      },
    );
  }

  /// Create a new local conversation from remote data. Public so the
  /// orchestrator's attachment-recovery callback can recreate a parent
  /// conversation that wasn't picked up by the incremental pull.
  Future<void> createLocalConversation(
    String syncId,
    Map<String, dynamic> data,
    int revision, {
    String? runId,
  }) async {
    // Resolve folder reference (folderSyncId -> local folderId)
    int? folderId;
    final folderSyncId = data['folder_sync_id'] as String?;
    final projectId = await _context.projectIdForFolderSyncId(folderSyncId);
    if (folderSyncId != null && projectId == null) {
      final folder =
          await (_db.select(_db.folders)
                ..where((t) => t.syncId.equals(folderSyncId))
                ..where((t) => t.isDeleted.equals(false)))
              .getSingleOrNull();
      folderId = folder?.id;
      if (folderId == null) {
        AppLogger.instance.event(
          LogEvents.syncParentResolutionDegraded,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('conversation'),
            'relation': LogValue.token('folder'),
            'phase': LogValue.token('create'),
            'entityRef': LogValue.ref(LogRef.uuid(syncId)),
            'parentRef': LogValue.ref(LogRef.uuid(folderSyncId)),
          },
        );
      } else {
        AppLogger.instance.event(
          LogEvents.syncParentResolutionTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('conversation'),
            'relation': LogValue.token('folder'),
            'phase': LogValue.token('create'),
            'entityRef': LogValue.ref(LogRef.uuid(syncId)),
            'parentRef': LogValue.ref(LogRef.uuid(folderSyncId)),
            'parentRowRef': LogValue.ref(LogRef.rowId(folderId)),
          },
        );
      }
    }

    // Stable identity survives renames; older clients still send only a name.
    int? systemPromptId;
    final promptSyncId = data['system_prompt_sync_id'] as String?;
    // Only legacy documents without an identity may resolve by name.
    final promptName =
        data.containsKey('system_prompt_sync_id') && promptSyncId == null
        ? null
        : data['system_prompt_name'] as String?;
    if (promptSyncId != null || promptName != null) {
      final link = await _resolvePromptLink(
        syncId: promptSyncId,
        name: promptName,
      );
      systemPromptId = link.id;
      if (systemPromptId == null) {
        AppLogger.instance.event(
          LogEvents.syncParentResolutionDegraded,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('conversation'),
            'relation': LogValue.token('system_prompt'),
            'phase': LogValue.token('create'),
            'entityRef': LogValue.ref(LogRef.uuid(syncId)),
            'reason': LogValue.token(link.reason!),
            'matchedBy': LogValue.token(link.by),
          },
        );
        if (link.reason == 'parent_missing') {
          // Keep the remote row behind its cursor until settings imports the
          // persona. Acknowledging a null FK would erase the original link.
          throw const SyncReasonException(SyncStatusReason.pendingDependencies);
        }
      } else {
        AppLogger.instance.event(
          LogEvents.syncParentResolutionTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('conversation'),
            'relation': LogValue.token('system_prompt'),
            'phase': LogValue.token('create'),
            'entityRef': LogValue.ref(LogRef.uuid(syncId)),
            'parentRowRef': LogValue.ref(LogRef.rowId(systemPromptId)),
            'matchedBy': LogValue.token(link.by),
          },
        );
      }
    }

    // Parse timestamps from remote data
    final createdAtStr = data['created_at'] as String?;
    final updatedAtStr = data['updated_at'] as String?;
    final lastReadAtStr = data['last_read_at'] as String?;

    final createdAt = createdAtStr != null
        ? DateTime.tryParse(createdAtStr) ?? DateTime.now()
        : DateTime.now();
    final updatedAt = updatedAtStr != null
        ? DateTime.tryParse(updatedAtStr) ?? DateTime.now()
        : DateTime.now();
    final lastReadAt = lastReadAtStr != null
        ? DateTime.tryParse(lastReadAtStr)
        : null;

    final isBookmarked = await ConversationPreferencesStore(
      _db,
    ).bookmarkFor(syncId, data['is_bookmarked'] as bool? ?? false);
    _context.requireOwner();
    final id = await _db
        .into(_db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: data['title'] as String? ?? 'Synced Conversation',
            emoji: Value(data['emoji'] as String?),
            modelId: Value(data['model_id'] as String?),
            providerId: Value(data['provider_id'] as String?),
            agentSettings: Value(data['agent_settings'] as String?),
            isAgentic: Value(data['is_agentic'] as bool? ?? false),
            isBookmarked: Value(isBookmarked),
            folderId: Value(folderId),
            projectId: Value(projectId),
            systemPromptId: Value(systemPromptId),
            createdAt: Value(createdAt), // Preserve original timestamp
            updatedAt: Value(updatedAt), // Preserve update timestamp
            lastReadAt: Value(lastReadAt), // Preserve read status
            syncId: Value(syncId),
            syncedAt: Value(DateTime.now()),
            localRevision: Value(revision),
            pendingSync: const Value(false),
          ),
        );
    await _ensureLegacyBookmarkMirror(id, syncId, data, revision);
    AppLogger.instance.event(
      LogEvents.syncEntityApplyTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('conversation'),
        'phase': LogValue.token('insert'),
        'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        'revision': LogValue.number(revision),
        'hasFolder': LogValue.flag(folderId != null),
        'hasSystemPrompt': LogValue.flag(systemPromptId != null),
      },
    );
  }

  /// Update an existing local conversation
  ///
  /// [serverUpdatedAt] - when provided, stored as syncedAt instead of
  /// DateTime.now(). Using the server's timestamp eliminates clock-skew
  /// issues when comparing against future server timestamps.
  Future<void> updateLocalConversation(
    int id,
    Map<String, dynamic> data,
    String syncId,
    int revision, {
    DateTime? serverUpdatedAt,
    String? runId,
  }) async {
    // Resolve folder reference (folderSyncId -> local folderId)
    int? folderId;
    final folderSyncId = data['folder_sync_id'] as String?;
    final projectId = await _context.projectIdForFolderSyncId(folderSyncId);
    if (folderSyncId != null && projectId == null) {
      final folder =
          await (_db.select(_db.folders)
                ..where((t) => t.syncId.equals(folderSyncId))
                ..where((t) => t.isDeleted.equals(false)))
              .getSingleOrNull();
      folderId = folder?.id;
      if (folderId == null) {
        AppLogger.instance.event(
          LogEvents.syncParentResolutionDegraded,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('conversation'),
            'relation': LogValue.token('folder'),
            'phase': LogValue.token('update'),
            'rowRef': LogValue.ref(LogRef.rowId(id)),
            'entityRef': LogValue.ref(LogRef.uuid(syncId)),
            'parentRef': LogValue.ref(LogRef.uuid(folderSyncId)),
          },
        );
      }
    }

    // Stable identity survives renames; older clients still send only a name.
    // A present-but-null sync id is an explicit "no persona" and clears the
    // link; older clients send no sync id key and leave the link unchanged.
    int? systemPromptId;
    final promptSyncId = data['system_prompt_sync_id'] as String?;
    // Only legacy documents without an identity may resolve by name.
    final promptName =
        data.containsKey('system_prompt_sync_id') && promptSyncId == null
        ? null
        : data['system_prompt_name'] as String?;
    final writesPromptLink =
        data.containsKey('system_prompt_sync_id') || promptName != null;
    if (promptSyncId != null || promptName != null) {
      final link = await _resolvePromptLink(
        syncId: promptSyncId,
        name: promptName,
      );
      systemPromptId = link.id;
      if (systemPromptId == null) {
        AppLogger.instance.event(
          LogEvents.syncParentResolutionDegraded,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('conversation'),
            'relation': LogValue.token('system_prompt'),
            'phase': LogValue.token('update'),
            'rowRef': LogValue.ref(LogRef.rowId(id)),
            'entityRef': LogValue.ref(LogRef.uuid(syncId)),
            'reason': LogValue.token(link.reason!),
            'matchedBy': LogValue.token(link.by),
          },
        );
        if (link.reason == 'parent_missing') {
          // Keep the remote row behind its cursor until settings imports the
          // persona. Acknowledging a null FK would erase the original link.
          throw const SyncReasonException(SyncStatusReason.pendingDependencies);
        }
      } else if (promptSyncId != null) {
        AppLogger.instance.event(
          LogEvents.syncParentResolutionTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('conversation'),
            'relation': LogValue.token('system_prompt'),
            'phase': LogValue.token('update'),
            'rowRef': LogValue.ref(LogRef.rowId(id)),
            'entityRef': LogValue.ref(LogRef.uuid(syncId)),
            'parentRowRef': LogValue.ref(LogRef.rowId(systemPromptId)),
            'matchedBy': LogValue.token(link.by),
          },
        );
      }
    }

    // Parse timestamps from remote data
    final updatedAtStr = data['updated_at'] as String?;
    final lastReadAtStr = data['last_read_at'] as String?;

    final updatedAt = updatedAtStr != null
        ? DateTime.tryParse(updatedAtStr) ?? DateTime.now()
        : DateTime.now();

    // For lastReadAt, use the MAX of local and remote to never go backwards
    // (read status should only move forward in time)
    DateTime? lastReadAt;
    if (lastReadAtStr != null) {
      final remoteLastReadAt = DateTime.tryParse(lastReadAtStr);
      if (remoteLastReadAt != null) {
        // Get current local value
        final local = await (_db.select(
          _db.conversations,
        )..where((t) => t.id.equals(id))).getSingleOrNull();
        final localLastReadAt = local?.lastReadAt;

        // Use whichever is newer (or remote if local is null)
        if (localLastReadAt == null ||
            remoteLastReadAt.isAfter(localLastReadAt)) {
          lastReadAt = remoteLastReadAt;
        }
      }
    }

    final isBookmarked = await ConversationPreferencesStore(
      _db,
    ).bookmarkFor(syncId, data['is_bookmarked'] as bool? ?? false);
    _context.requireOwner();
    await (_db.update(_db.conversations)..where((t) => t.id.equals(id))).write(
      ConversationsCompanion(
        title: Value(data['title'] as String? ?? 'Synced Conversation'),
        emoji: Value(data['emoji'] as String?),
        modelId: Value(data['model_id'] as String?),
        providerId: Value(data['provider_id'] as String?),
        agentSettings: Value(data['agent_settings'] as String?),
        isAgentic: Value(data['is_agentic'] as bool? ?? false),
        isBookmarked: Value(isBookmarked),
        folderId: Value(folderId),
        projectId: Value(projectId),
        systemPromptId: writesPromptLink
            ? Value(systemPromptId)
            : const Value.absent(),
        updatedAt: Value(updatedAt), // Preserve update timestamp
        // Only update lastReadAt if remote is newer (never go backwards)
        lastReadAt: lastReadAt != null
            ? Value(lastReadAt)
            : const Value.absent(),
        syncedAt: Value(serverUpdatedAt ?? DateTime.now()),
        localRevision: Value(revision),
        pendingSync: const Value(false),
      ),
    );
    await _ensureLegacyBookmarkMirror(id, syncId, data, revision);
    AppLogger.instance.event(
      LogEvents.syncEntityApplyTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('conversation'),
        'phase': LogValue.token('update'),
        'rowRef': LogValue.ref(LogRef.rowId(id)),
        'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        'revision': LogValue.number(revision),
      },
    );
  }

  /// Create a new local message from remote data
  Future<void> createLocalMessage(
    int conversationId,
    String syncId,
    Map<String, dynamic> data,
    int revision, {
    String? runId,
  }) async {
    // Parse the original createdAt from remote data
    final createdAtStr = data['created_at'] as String?;
    final createdAt = createdAtStr != null
        ? DateTime.tryParse(createdAtStr) ?? DateTime.now()
        : DateTime.now();

    _context.requireOwner();
    final messageId = await _db
        .into(_db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversationId,
            content: data['content'] as String? ?? '',
            thinkingContent: Value(data['thinking_content'] as String?),
            role: MessageRole.values.firstWhere(
              (r) => r.name == data['role'],
              orElse: () => MessageRole.assistant,
            ),
            status: MessageStatus.values.firstWhere(
              (s) => s.name == data['status'],
              orElse: () => MessageStatus.sent,
            ),
            modelId: Value(data['model_id'] as String?),
            tokenCount: Value(data['token_count'] as int?),
            promptTokens: Value(data['prompt_tokens'] as int?),
            completionTokens: Value(data['completion_tokens'] as int?),
            generationId: Value(data['generation_id'] as String?),
            cost: Value(data['cost'] as double?),
            webSearchUsed: Value(data['web_search_used'] as bool? ?? false),
            searchCost: Value(data['search_cost'] as double?),
            toolCalls: Value(data['tool_calls'] as String?),
            toolCallId: Value(data['tool_call_id'] as String?),
            requestMetadata: Value(data['request_metadata'] as String?),
            createdAt: Value(createdAt), // Preserve original timestamp
            syncId: Value(syncId),
            syncedAt: Value(DateTime.now()),
            localRevision: Value(revision),
            pendingSync: const Value(false),
          ),
        );

    // Create citations if present in the synced data
    final citationsData = data['citations'] as List<dynamic>?;
    if (citationsData != null && citationsData.isNotEmpty) {
      for (final citationData in citationsData) {
        final citation = citationData as Map<String, dynamic>;
        _context.requireOwner();
        await _db
            .into(_db.citations)
            .insert(
              CitationsCompanion.insert(
                messageId: messageId,
                url: citation['url'] as String? ?? '',
                title: Value(citation['title'] as String?),
                snippet: Value(citation['snippet'] as String?),
                startIndex: Value(citation['start_index'] as int?),
                endIndex: Value(citation['end_index'] as int?),
                citationIndex: Value(citation['citation_index'] as int?),
              ),
            );
      }
      AppLogger.instance.event(
        LogEvents.syncEntityApplyTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('citation'),
          'phase': LogValue.token('message_create'),
          'count': LogValue.count(citationsData.length),
          'parentRef': LogValue.ref(LogRef.uuid(syncId)),
        },
      );
    }
  }

  /// Update an existing local message
  Future<void> updateLocalMessage(
    int id,
    Map<String, dynamic> data,
    String syncId,
    int revision, {
    DateTime? serverUpdatedAt,
    String? runId,
  }) async {
    _context.requireOwner();
    await (_db.update(_db.messages)..where((t) => t.id.equals(id))).write(
      MessagesCompanion(
        content: Value(data['content'] as String? ?? ''),
        thinkingContent: Value(data['thinking_content'] as String?),
        // CRITICAL: Must sync status to fix messages stuck as 'streaming'
        status: Value(
          MessageStatus.values.firstWhere(
            (s) => s.name == data['status'],
            orElse: () => MessageStatus.sent,
          ),
        ),
        modelId: Value(data['model_id'] as String?),
        tokenCount: Value(data['token_count'] as int?),
        promptTokens: Value(data['prompt_tokens'] as int?),
        completionTokens: Value(data['completion_tokens'] as int?),
        generationId: Value(data['generation_id'] as String?),
        cost: Value(data['cost'] as double?),
        webSearchUsed: Value(data['web_search_used'] as bool? ?? false),
        searchCost: Value(data['search_cost'] as double?),
        toolCalls: Value(data['tool_calls'] as String?),
        toolCallId: Value(data['tool_call_id'] as String?),
        requestMetadata:
            data.containsKey('request_metadata') &&
                data['request_metadata'] != null
            ? Value(data['request_metadata'] as String?)
            : const Value.absent(),
        syncedAt: Value(serverUpdatedAt ?? DateTime.now()),
        localRevision: Value(revision),
        pendingSync: const Value(false),
      ),
    );

    // Update citations if present in the synced data
    final citationsData = data['citations'] as List<dynamic>?;
    if (citationsData != null && citationsData.isNotEmpty) {
      // Check if we already have citations for this message
      final existingCitations = await (_db.select(
        _db.citations,
      )..where((t) => t.messageId.equals(id))).get();

      // Only create citations if we don't have any
      // (citations are immutable once created - they come from web search)
      if (existingCitations.isEmpty) {
        for (final citationData in citationsData) {
          final citation = citationData as Map<String, dynamic>;
          _context.requireOwner();
          await _db
              .into(_db.citations)
              .insert(
                CitationsCompanion.insert(
                  messageId: id,
                  url: citation['url'] as String? ?? '',
                  title: Value(citation['title'] as String?),
                  snippet: Value(citation['snippet'] as String?),
                  startIndex: Value(citation['start_index'] as int?),
                  endIndex: Value(citation['end_index'] as int?),
                  citationIndex: Value(citation['citation_index'] as int?),
                ),
              );
        }
        AppLogger.instance.event(
          LogEvents.syncEntityApplyTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('citation'),
            'phase': LogValue.token('message_update'),
            'count': LogValue.count(citationsData.length),
            'parentRowRef': LogValue.ref(LogRef.rowId(id)),
            'parentRef': LogValue.ref(LogRef.uuid(syncId)),
          },
        );
      }
    }
  }

  /// Parse an AgentMemoryType from its stored `.name`, defaulting to `record`
  /// (the generic type) if the value is unknown.
  AgentMemoryType _agentMemoryType(String? name) {
    return AgentMemoryType.values.firstWhere(
      (t) => t.name == name,
      orElse: () => AgentMemoryType.record,
    );
  }

  /// Parse an AgentMemoryScope from its stored `.name`, defaulting to `global`.
  AgentMemoryScope agentMemoryScope(String? name) {
    return AgentMemoryScope.values.firstWhere(
      (s) => s.name == name,
      orElse: () => AgentMemoryScope.global,
    );
  }

  AgentMemoryStatus _agentMemoryStatus(String? name) {
    return AgentMemoryStatus.values.firstWhere(
      (s) => s.name == name,
      orElse: () => AgentMemoryStatus.active,
    );
  }

  AgentMemorySourceKind _agentMemorySourceKind(String? name) {
    return AgentMemorySourceKind.values.firstWhere(
      (k) => k.name == name,
      orElse: () => AgentMemorySourceKind.user,
    );
  }

  DateTime _agentMemoryDate(Object? raw) {
    if (raw is String) return DateTime.tryParse(raw) ?? DateTime.now();
    return DateTime.now();
  }

  /// Create a new local agent memory from remote data. Local-only FK
  /// provenance (sourceAgentRunId / sourceProjectFileId / sourceWorkspaceFileId)
  /// is intentionally left null — those reference device-local rows that don't
  /// sync. Scope routing ids are resolved by the caller.
  Future<void> createLocalAgentMemory(
    String syncId,
    Map<String, dynamic> data,
    int revision, {
    required AgentMemoryScope scope,
    required int? projectId,
    required int? conversationId,
    String? runId,
  }) async {
    final deletedAtStr = data['deleted_at'] as String?;
    _context.requireOwner();
    await _db
        .into(_db.agentMemories)
        .insert(
          AgentMemoriesCompanion.insert(
            memoryUuid: data['memory_uuid'] as String,
            type: _agentMemoryType(data['type'] as String?),
            title: data['title'] as String? ?? '',
            summary: data['summary'] as String? ?? '',
            detailsJson: Value(data['details_json'] as String?),
            scope: scope,
            projectId: Value(projectId),
            conversationId: Value(conversationId),
            sourceKind: Value(
              _agentMemorySourceKind(data['source_kind'] as String?),
            ),
            sourceLabel: Value(data['source_label'] as String?),
            provenanceJson: Value(data['provenance_json'] as String?),
            confidence: Value((data['confidence'] as num?)?.toDouble() ?? 1.0),
            confidenceReason: Value(data['confidence_reason'] as String?),
            isUserVisible: Value(data['is_user_visible'] as bool? ?? true),
            includeInHydration: Value(
              data['include_in_hydration'] as bool? ?? true,
            ),
            status: Value(_agentMemoryStatus(data['status'] as String?)),
            createdAt: Value(_agentMemoryDate(data['created_at'])),
            updatedAt: Value(_agentMemoryDate(data['updated_at'])),
            deletedAt: Value(
              deletedAtStr == null ? null : DateTime.tryParse(deletedAtStr),
            ),
            createdBy: Value(data['created_by'] as String? ?? 'user'),
            updatedBy: Value(data['updated_by'] as String? ?? 'user'),
            deletedBy: Value(data['deleted_by'] as String?),
            isDeleted: const Value(false),
            syncId: Value(syncId),
            localRevision: Value(revision),
            pendingSync: const Value(false),
          ),
        );
    AppLogger.instance.event(
      LogEvents.syncEntityApplyTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('agent_memory'),
        'phase': LogValue.token('insert'),
        'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        'revision': LogValue.number(revision),
      },
    );
  }

  /// Update an existing local agent memory with remote data.
  Future<void> updateLocalAgentMemory(
    int id,
    String syncId,
    Map<String, dynamic> data,
    int revision, {
    required AgentMemoryScope scope,
    required int? projectId,
    required int? conversationId,
  }) async {
    final deletedAtStr = data['deleted_at'] as String?;
    _context.requireOwner();
    await (_db.update(_db.agentMemories)..where((t) => t.id.equals(id))).write(
      AgentMemoriesCompanion(
        syncId: Value(syncId),
        type: Value(_agentMemoryType(data['type'] as String?)),
        title: Value(data['title'] as String? ?? ''),
        summary: Value(data['summary'] as String? ?? ''),
        detailsJson: Value(data['details_json'] as String?),
        scope: Value(scope),
        projectId: Value(projectId),
        conversationId: Value(conversationId),
        sourceKind: Value(
          _agentMemorySourceKind(data['source_kind'] as String?),
        ),
        sourceLabel: Value(data['source_label'] as String?),
        provenanceJson: Value(data['provenance_json'] as String?),
        confidence: Value((data['confidence'] as num?)?.toDouble() ?? 1.0),
        confidenceReason: Value(data['confidence_reason'] as String?),
        isUserVisible: Value(data['is_user_visible'] as bool? ?? true),
        includeInHydration: Value(
          data['include_in_hydration'] as bool? ?? true,
        ),
        status: Value(_agentMemoryStatus(data['status'] as String?)),
        updatedAt: Value(_agentMemoryDate(data['updated_at'])),
        deletedAt: Value(
          deletedAtStr == null ? null : DateTime.tryParse(deletedAtStr),
        ),
        updatedBy: Value(data['updated_by'] as String? ?? 'user'),
        deletedBy: Value(data['deleted_by'] as String?),
        isDeleted: const Value(false),
        localRevision: Value(revision),
        pendingSync: const Value(false),
      ),
    );
  }

  AgentRunStatus _agentRunStatus(String? name) {
    return AgentRunStatus.values.firstWhere(
      (status) => status.name == name,
      orElse: () => AgentRunStatus.failed,
    );
  }

  AgentRunStepStatus _agentRunStepStatus(String? name) {
    return AgentRunStepStatus.values.firstWhere(
      (status) => status.name == name,
      orElse: () => AgentRunStepStatus.failed,
    );
  }

  DateTime _agentRunDate(Object? raw) {
    if (raw is String) return DateTime.tryParse(raw) ?? DateTime.now();
    return DateTime.now();
  }

  DateTime? _nullableAgentRunDate(Object? raw) {
    return raw is String ? DateTime.tryParse(raw) : null;
  }

  Future<int> createLocalAgentRun(
    String syncId,
    Map<String, dynamic> data,
    int revision, {
    required int? conversationId,
    required int? assistantMessageId,
    required int? parentRunId,
    String? runId,
  }) async {
    _context.requireOwner();
    final id = await _db
        .into(_db.agentRuns)
        .insert(
          AgentRunsCompanion.insert(
            parentRunId: Value(parentRunId),
            conversationId: Value(conversationId),
            assistantMessageId: Value(assistantMessageId),
            title: data['title'] as String? ?? '',
            query: data['query'] as String? ?? '',
            runType: Value(data['run_type'] as String? ?? 'research'),
            status: _agentRunStatus(data['status'] as String?),
            resultMarkdown: Value(data['result_markdown'] as String?),
            errorMessage: Value(data['error_message'] as String?),
            metadata: Value(data['metadata'] as String?),
            createdAt: Value(_agentRunDate(data['created_at'])),
            updatedAt: Value(_agentRunDate(data['updated_at'])),
            completedAt: Value(_nullableAgentRunDate(data['completed_at'])),
            syncId: Value(syncId),
            localRevision: Value(revision),
            pendingSync: const Value(false),
            isDeleted: const Value(false),
          ),
        );
    await _replaceLocalAgentRunSteps(id, data['steps']);
    AppLogger.instance.event(
      LogEvents.syncEntityApplyTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('agent_run'),
        'phase': LogValue.token('insert'),
        'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        'revision': LogValue.number(revision),
      },
    );
    return id;
  }

  Future<void> updateLocalAgentRun(
    int id,
    String syncId,
    Map<String, dynamic> data,
    int revision, {
    required int? conversationId,
    required int? assistantMessageId,
    required int? parentRunId,
  }) async {
    _context.requireOwner();
    await (_db.update(_db.agentRuns)..where((t) => t.id.equals(id))).write(
      AgentRunsCompanion(
        parentRunId: Value(parentRunId),
        conversationId: Value(conversationId),
        assistantMessageId: Value(assistantMessageId),
        title: Value(data['title'] as String? ?? ''),
        query: Value(data['query'] as String? ?? ''),
        runType: Value(data['run_type'] as String? ?? 'research'),
        status: Value(_agentRunStatus(data['status'] as String?)),
        progressLabel: const Value(null),
        resultMarkdown: Value(data['result_markdown'] as String?),
        errorMessage: Value(data['error_message'] as String?),
        metadata: Value(data['metadata'] as String?),
        createdAt: Value(_agentRunDate(data['created_at'])),
        updatedAt: Value(_agentRunDate(data['updated_at'])),
        completedAt: Value(_nullableAgentRunDate(data['completed_at'])),
        syncId: Value(syncId),
        localRevision: Value(revision),
        pendingSync: const Value(false),
        isDeleted: const Value(false),
      ),
    );
    await _replaceLocalAgentRunSteps(id, data['steps']);
  }

  Future<void> _replaceLocalAgentRunSteps(int runId, Object? rawSteps) async {
    _context.requireOwner();
    await (_db.delete(
      _db.agentRunSteps,
    )..where((step) => step.runId.equals(runId))).go();
    if (rawSteps is! List) return;

    final steps = rawSteps.whereType<Map>().toList(growable: false)
      ..sort(
        (a, b) => ((a['step_index'] as num?)?.toInt() ?? 0).compareTo(
          (b['step_index'] as num?)?.toInt() ?? 0,
        ),
      );
    for (final raw in steps) {
      final step = Map<String, dynamic>.from(raw);
      final now = DateTime.now();
      _context.requireOwner();
      await _db
          .into(_db.agentRunSteps)
          .insert(
            AgentRunStepsCompanion.insert(
              runId: runId,
              stepIndex: (step['step_index'] as num?)?.toInt() ?? 0,
              title: step['title'] as String? ?? '',
              detail: Value(step['detail'] as String?),
              capability: Value(step['capability'] as String?),
              status: _agentRunStepStatus(step['status'] as String?),
              inputJson: Value(step['input_json'] as String?),
              outputJson: Value(step['output_json'] as String?),
              errorMessage: Value(step['error_message'] as String?),
              startedAt: Value(_nullableAgentRunDate(step['started_at'])),
              completedAt: Value(_nullableAgentRunDate(step['completed_at'])),
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
    }
  }
}
