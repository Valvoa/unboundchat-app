import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/sync/sync_queue_manager.dart';
import '../../domain/agent_lexical_relevance.dart';
import '../../domain/agent_memory.dart';
import '../../domain/agent_memory_relevance_scorer.dart';
import 'agent_memory_candidate_query.dart';

part 'agent_memory_archive_deletion.dart';

enum AgentMemoryWriteAction { created, merged, superseded }

/// Result of an agent-proposed memory write, describing whether the draft
/// became a new row, merged into a near-duplicate, or superseded a prior
/// memory.
class AgentMemoryWriteOutcome {
  const AgentMemoryWriteOutcome({
    required this.memory,
    required this.action,
    this.supersededMemoryUuid,
  });

  final AgentMemory memory;
  final AgentMemoryWriteAction action;
  final String? supersededMemoryUuid;
}

/// Persists, queries, and optionally syncs user-visible agent memories.
class AgentMemoryRepository {
  /// [syncQueueManager] is optional so tests and sync-disabled callers can
  /// construct the repository without the sync stack (mirrors
  /// [ToolDataRepository]). When present, syncable-type memory writes are
  /// enqueued for multi-device sync.
  AgentMemoryRepository(this._db, [this._syncQueueManager])
    : _relevanceScorer = const LexicalRelevanceScorer();

  AgentMemoryRepository.withScorer(
    this._db, {
    required AgentMemoryRelevanceScorer relevanceScorer,
    SyncQueueManager? syncQueueManager,
  }) : _syncQueueManager = syncQueueManager,
       _relevanceScorer = relevanceScorer;

  final AppDatabase _db;
  final SyncQueueManager? _syncQueueManager;
  final AgentMemoryRelevanceScorer _relevanceScorer;
  final _uuid = const Uuid();

  Stream<List<AgentMemory>> watchMemories(AgentMemoryFilter filter) {
    return _memoryQuery(filter).watch();
  }

  Future<List<AgentMemory>> listMemories(
    AgentMemoryFilter filter, {
    int? limit,
  }) {
    return _memoryQuery(filter, limit: limit).get();
  }

  Future<AgentMemory?> getMemoryByUuid(
    String uuid, {
    bool includeDeleted = false,
  }) {
    final safeUuid = _requiredIdentifier(
      uuid,
      'uuid',
      AgentMemoryLimits.maxUuidChars,
    );
    final query = _db.select(_db.agentMemories)
      ..where((t) => t.memoryUuid.equals(safeUuid));
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    return query.getSingleOrNull();
  }

  Future<AgentMemory> createApprovedMemory(
    AgentMemoryDraft draft, {
    String actor = 'user',
  }) {
    return _db.transaction(() async {
      final safeActor = _actor(actor);
      final safeUuid = draft.memoryUuid == null
          ? _uuid.v4()
          : _requiredIdentifier(
              draft.memoryUuid!,
              'memoryUuid',
              AgentMemoryLimits.maxUuidChars,
            );
      final safeTitle = _requiredText(
        draft.title,
        'title',
        AgentMemoryLimits.maxTitleChars,
      );
      final safeSummary = _requiredText(
        draft.summary,
        'summary',
        AgentMemoryLimits.maxSummaryChars,
      );
      final safeDetails = _jsonObject(
        draft.details,
        'details',
        AgentMemoryLimits.maxDetailsJsonBytes,
      );
      final safeProvenance = _jsonObject(
        draft.provenance,
        'provenance',
        AgentMemoryLimits.maxProvenanceJsonBytes,
      );
      final safeSourceLabel = _optionalText(
        draft.sourceLabel,
        'sourceLabel',
        AgentMemoryLimits.maxSourceLabelChars,
      );
      final safeConfidence = _confidence(draft.confidence);
      final safeConfidenceReason = _optionalText(
        draft.confidenceReason,
        'confidenceReason',
        AgentMemoryLimits.maxConfidenceReasonChars,
      );
      final scope = await _validatedScope(
        scope: draft.scope,
        projectId: draft.projectId,
        conversationId: draft.conversationId,
      );
      await _validateSourceReferences(
        sourceAgentRunId: draft.sourceAgentRunId,
        sourceProjectFileId: draft.sourceProjectFileId,
        sourceWorkspaceFileId: draft.sourceWorkspaceFileId,
      );

      final now = DateTime.now();
      // Only syncable-type memories are marked pending / enqueued for sync
      // (see [agentMemorySyncableTypes]).
      final syncable = isSyncableAgentMemoryType(draft.type);
      final id = await _db
          .into(_db.agentMemories)
          .insert(
            AgentMemoriesCompanion.insert(
              memoryUuid: safeUuid,
              type: draft.type,
              title: safeTitle,
              summary: safeSummary,
              detailsJson: Value(safeDetails),
              scope: scope.scope,
              projectId: Value(scope.projectId),
              conversationId: Value(scope.conversationId),
              sourceKind: Value(draft.sourceKind),
              sourceLabel: Value(safeSourceLabel),
              sourceAgentRunId: Value(draft.sourceAgentRunId),
              sourceProjectFileId: Value(draft.sourceProjectFileId),
              sourceWorkspaceFileId: Value(draft.sourceWorkspaceFileId),
              provenanceJson: Value(safeProvenance),
              confidence: Value(safeConfidence),
              confidenceReason: Value(safeConfidenceReason),
              isUserVisible: const Value(true),
              includeInHydration: Value(draft.includeInHydration),
              status: Value(draft.status),
              createdAt: Value(now),
              updatedAt: Value(now),
              createdBy: Value(safeActor),
              updatedBy: Value(safeActor),
              pendingSync: Value(syncable),
              localRevision: Value(syncable ? 1 : 0),
            ),
          );
      if (syncable) {
        await _syncQueueManager?.enqueueAgentMemory(
          agentMemoryId: id,
          operation: SyncOperation.create,
        );
      }
      return (_db.select(
        _db.agentMemories,
      )..where((t) => t.id.equals(id))).getSingle();
    });
  }

  /// Creates an agent-proposed memory, merging into a near-identical active
  /// memory of the same scope/type instead of inserting a duplicate, or —
  /// when [supersedesUuid] is given — archiving that memory and linking the
  /// replacement through provenance. All content passes the same privacy
  /// validation as [createApprovedMemory].
  Future<AgentMemoryWriteOutcome> createOrMergeAgentRunMemory(
    AgentMemoryDraft draft, {
    String? supersedesUuid,
    String actor = 'agent',
  }) {
    return _db.transaction(() async {
      // Validate content up front so rejected drafts never reach the
      // dedup comparison or supersede archival.
      final safeTitle = _requiredText(
        draft.title,
        'title',
        AgentMemoryLimits.maxTitleChars,
      );
      final safeSummary = _requiredText(
        draft.summary,
        'summary',
        AgentMemoryLimits.maxSummaryChars,
      );

      if (supersedesUuid != null) {
        final previous = await getMemoryByUuid(supersedesUuid);
        if (previous == null || previous.status != AgentMemoryStatus.active) {
          throw ArgumentError.value(
            'supersedesUuid',
            'supersedesUuid',
            'Unknown or inactive memory.',
          );
        }
        final created = await createApprovedMemory(
          _draftWithProvenance(draft, {'supersedes': previous.memoryUuid}),
          actor: actor,
        );
        await updateMemory(
          previous.memoryUuid,
          AgentMemoryPatch(
            status: AgentMemoryStatus.archived,
            provenance: {
              ..._decodeProvenance(previous.provenanceJson),
              'supersededBy': created.memoryUuid,
            },
          ),
          actor: actor,
        );
        return AgentMemoryWriteOutcome(
          memory: created,
          action: AgentMemoryWriteAction.superseded,
          supersededMemoryUuid: previous.memoryUuid,
        );
      }

      final duplicate = _closestDuplicate(
        safeTitle,
        safeSummary,
        await listMemories(
          AgentMemoryFilter(
            scopes: {draft.scope},
            types: {draft.type},
            statuses: const {AgentMemoryStatus.active},
            projectId: draft.scope == AgentMemoryScope.project
                ? draft.projectId
                : null,
            conversationId: draft.scope == AgentMemoryScope.conversation
                ? draft.conversationId
                : null,
          ),
          limit: AgentMemoryLimits.maxHydrationLimit,
        ),
      );
      if (duplicate != null) {
        final merged = await updateMemory(
          duplicate.memoryUuid,
          AgentMemoryPatch(
            summary: draft.summary,
            confidence: draft.confidence,
            sourceAgentRunId: draft.sourceAgentRunId,
            provenance: _provenanceWithMergedRun(
              duplicate.provenanceJson,
              draft.sourceAgentRunId,
            ),
          ),
          actor: actor,
        );
        if (merged != null) {
          return AgentMemoryWriteOutcome(
            memory: merged,
            action: AgentMemoryWriteAction.merged,
          );
        }
      }

      final created = await createApprovedMemory(draft, actor: actor);
      return AgentMemoryWriteOutcome(
        memory: created,
        action: AgentMemoryWriteAction.created,
      );
    });
  }

  Future<AgentMemory?> getUserProfileMemory({bool includeDeleted = false}) {
    return getMemoryByUuid(
      agentUserProfileMemoryUuid,
      includeDeleted: includeDeleted,
    );
  }

  /// Upserts a bounded model-inferred user-profile draft. Model output is
  /// excluded from hydration until the user reviews and enables the row.
  /// Returns null when the user has soft-deleted the profile row — deletion is
  /// treated as an opt-out and the profile is never resurrected by the agent.
  Future<AgentMemory?> upsertUserProfileMemory({
    required String summary,
    int? sourceAgentRunId,
    String actor = 'agent',
  }) {
    return _db.transaction(() async {
      final existing = await getMemoryByUuid(
        agentUserProfileMemoryUuid,
        includeDeleted: true,
      );
      if (existing != null && existing.isDeleted) return null;

      var bounded = summary.trim();
      if (bounded.length > agentUserProfileMaxChars) {
        bounded = bounded.substring(0, agentUserProfileMaxChars).trim();
      }

      if (existing == null) {
        return createApprovedMemory(
          AgentMemoryDraft(
            memoryUuid: agentUserProfileMemoryUuid,
            type: AgentMemoryType.profile,
            title: _userProfileTitle,
            summary: bounded,
            scope: AgentMemoryScope.global,
            sourceKind: AgentMemorySourceKind.agentRun,
            sourceAgentRunId: sourceAgentRunId,
            provenance: const {'writer': _userProfileWriter},
            confidence: 0.9,
            includeInHydration: false,
          ),
          actor: actor,
        );
      }
      return updateMemory(
        agentUserProfileMemoryUuid,
        AgentMemoryPatch(
          summary: bounded,
          sourceAgentRunId: sourceAgentRunId,
          provenance: const {'writer': _userProfileWriter},
          status: AgentMemoryStatus.active,
          includeInHydration: false,
        ),
        actor: actor,
      );
    });
  }

  Future<AgentMemory?> getUserDigestMemory({bool includeDeleted = false}) {
    return getMemoryByUuid(
      agentUserDigestMemoryUuid,
      includeDeleted: includeDeleted,
    );
  }

  /// Upserts a bounded model-inferred global-digest draft. Model output is
  /// excluded from hydration until the user reviews and enables the row.
  /// Returns null when the user has soft-deleted the digest row — deletion is
  /// treated as an opt-out and the digest is never resurrected by the agent.
  Future<AgentMemory?> upsertUserDigestMemory({
    required String summary,
    int? sourceAgentRunId,
    String actor = 'agent',
  }) {
    return _db.transaction(() async {
      final existing = await getMemoryByUuid(
        agentUserDigestMemoryUuid,
        includeDeleted: true,
      );
      if (existing != null && existing.isDeleted) return null;

      var bounded = summary.trim();
      if (bounded.length > agentUserDigestMaxChars) {
        bounded = bounded.substring(0, agentUserDigestMaxChars).trim();
      }

      if (existing == null) {
        return createApprovedMemory(
          AgentMemoryDraft(
            memoryUuid: agentUserDigestMemoryUuid,
            type: AgentMemoryType.profile,
            title: _userDigestTitle,
            summary: bounded,
            scope: AgentMemoryScope.global,
            sourceKind: AgentMemorySourceKind.agentRun,
            sourceAgentRunId: sourceAgentRunId,
            provenance: const {'writer': _userDigestWriter},
            confidence: 0.9,
            includeInHydration: false,
          ),
          actor: actor,
        );
      }
      return updateMemory(
        agentUserDigestMemoryUuid,
        AgentMemoryPatch(
          summary: bounded,
          sourceAgentRunId: sourceAgentRunId,
          provenance: const {'writer': _userDigestWriter},
          status: AgentMemoryStatus.active,
          includeInHydration: false,
        ),
        actor: actor,
      );
    });
  }

  /// Mechanical 80%-capacity signal for the digest. Returns true when a digest
  /// exists and its trimmed length has reached
  /// [agentUserDigestConsolidateThresholdChars]; the caller then asks the model
  /// to merge overlapping / drop stale entries before adding more. Semantic
  /// consolidation is the model's job — this never destructively edits the row;
  /// [upsertUserDigestMemory]'s hard clamp is the backstop.
  Future<bool> consolidateIfNeeded({String actor = 'agent'}) async {
    final digest = await getUserDigestMemory();
    if (digest == null) return false;
    return digest.summary.trim().length >=
        agentUserDigestConsolidateThresholdChars;
  }

  /// Fixed stored title; display surfaces localize via the reserved uuid.
  static const _userProfileTitle = 'User profile';
  static const _userProfileWriter = 'agent_profile_refresh';

  /// Fixed stored title; display surfaces localize via the reserved uuid.
  static const _userDigestTitle = 'User memory digest';
  static const _userDigestWriter = 'agent_digest_refresh';

  /// Finds the active memory closest to [safeTitle] and [safeContent].
  ///
  /// Normalized-equal titles match immediately. Other candidates must share
  /// at least two title tokens and reach a weighted title/content similarity
  /// of 0.7. Conservative matching avoids silently merging distinct memories.
  AgentMemory? _closestDuplicate(
    String safeTitle,
    String safeContent,
    List<AgentMemory> candidates,
  ) {
    final normalizedTitle = safeTitle.toLowerCase();
    final titleTokens = agentRelevanceTokens(safeTitle);
    AgentMemory? best;
    var bestSimilarity = 0.0;
    for (final candidate in candidates) {
      final candidateNormalized = _cleanText(candidate.title).toLowerCase();
      if (candidateNormalized == normalizedTitle) return candidate;
      if (titleTokens.isEmpty) continue;
      final candidateTokens = agentRelevanceTokens(candidate.title);
      if (candidateTokens.isEmpty) continue;
      final intersection = titleTokens.intersection(candidateTokens).length;
      if (intersection < 2) continue;
      final titleSimilarity = _relevanceScorer.similarity(
        safeTitle,
        candidate.title,
      );
      final contentSimilarity = _relevanceScorer.similarity(
        safeContent,
        candidate.summary,
      );
      final similarity = (0.6 * titleSimilarity) + (0.4 * contentSimilarity);
      if (similarity < 0.7) continue;
      if (best == null ||
          similarity > bestSimilarity ||
          (similarity == bestSimilarity &&
              candidate.updatedAt.isAfter(best.updatedAt))) {
        best = candidate;
        bestSimilarity = similarity;
      }
    }
    return best;
  }

  static AgentMemoryDraft _draftWithProvenance(
    AgentMemoryDraft draft,
    Map<String, dynamic> extra,
  ) {
    return AgentMemoryDraft(
      memoryUuid: draft.memoryUuid,
      type: draft.type,
      title: draft.title,
      summary: draft.summary,
      details: draft.details,
      scope: draft.scope,
      projectId: draft.projectId,
      conversationId: draft.conversationId,
      sourceKind: draft.sourceKind,
      sourceLabel: draft.sourceLabel,
      sourceAgentRunId: draft.sourceAgentRunId,
      sourceProjectFileId: draft.sourceProjectFileId,
      sourceWorkspaceFileId: draft.sourceWorkspaceFileId,
      provenance: {...?draft.provenance, ...extra},
      confidence: draft.confidence,
      confidenceReason: draft.confidenceReason,
      includeInHydration: draft.includeInHydration,
      status: draft.status,
    );
  }

  static Map<String, dynamic> _decodeProvenance(String? provenanceJson) {
    if (provenanceJson == null || provenanceJson.isEmpty) return {};
    try {
      final decoded = jsonDecode(provenanceJson);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
      throw const FormatException('Expected provenance object');
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentMemoryProvenanceDecodeDegraded,
        error: error,
        stackTrace: stackTrace,
      );
    }
    return {};
  }

  static Map<String, dynamic> _provenanceWithMergedRun(
    String? provenanceJson,
    int? sourceAgentRunId,
  ) {
    final provenance = _decodeProvenance(provenanceJson);
    if (sourceAgentRunId == null) return provenance;
    final existing = provenance['mergedFromRunIds'];
    final runIds = <int>[
      if (existing is List)
        for (final id in existing)
          if (id is int) id,
      sourceAgentRunId,
    ];
    // Bound the trail so provenance stays well under its size limit.
    provenance['mergedFromRunIds'] = runIds.length > 10
        ? runIds.sublist(runIds.length - 10)
        : runIds;
    return provenance;
  }

  Future<AgentMemory?> updateMemory(
    String uuid,
    AgentMemoryPatch patch, {
    String actor = 'user',
  }) {
    return _db.transaction(() async {
      final current = await getMemoryByUuid(uuid);
      if (current == null) return null;

      // Gate sync on the resulting type (a patch may change it).
      final syncable = isSyncableAgentMemoryType(patch.type ?? current.type);

      final scope = await _validatedScope(
        scope: patch.scope ?? current.scope,
        projectId: _nextProjectId(current, patch),
        conversationId: _nextConversationId(current, patch),
      );
      final nextSourceAgentRunId = patch.clearSourceAgentRunId
          ? null
          : patch.sourceAgentRunId ?? current.sourceAgentRunId;
      final nextSourceProjectFileId = patch.clearSourceProjectFileId
          ? null
          : patch.sourceProjectFileId ?? current.sourceProjectFileId;
      final nextSourceWorkspaceFileId = patch.clearSourceWorkspaceFileId
          ? null
          : patch.sourceWorkspaceFileId ?? current.sourceWorkspaceFileId;
      await _validateSourceReferences(
        sourceAgentRunId: nextSourceAgentRunId,
        sourceProjectFileId: nextSourceProjectFileId,
        sourceWorkspaceFileId: nextSourceWorkspaceFileId,
      );

      final count =
          await (_db.update(_db.agentMemories)..where(
                (t) =>
                    t.memoryUuid.equals(current.memoryUuid) &
                    t.isDeleted.equals(false) &
                    t.localRevision.equals(current.localRevision),
              ))
              .write(
                AgentMemoriesCompanion(
                  type: patch.type == null
                      ? const Value.absent()
                      : Value(patch.type!),
                  title: patch.title == null
                      ? const Value.absent()
                      : Value(
                          _requiredText(
                            patch.title!,
                            'title',
                            AgentMemoryLimits.maxTitleChars,
                          ),
                        ),
                  summary: patch.summary == null
                      ? const Value.absent()
                      : Value(
                          _requiredText(
                            patch.summary!,
                            'summary',
                            AgentMemoryLimits.maxSummaryChars,
                          ),
                        ),
                  detailsJson: _nullableJsonValue(
                    patch.details,
                    patch.clearDetails,
                    'details',
                    AgentMemoryLimits.maxDetailsJsonBytes,
                  ),
                  scope: Value(scope.scope),
                  projectId: Value(scope.projectId),
                  conversationId: Value(scope.conversationId),
                  sourceKind: patch.sourceKind == null
                      ? const Value.absent()
                      : Value(patch.sourceKind!),
                  sourceLabel:
                      patch.sourceLabel == null && !patch.clearSourceLabel
                      ? const Value.absent()
                      : Value(
                          patch.clearSourceLabel
                              ? null
                              : _optionalText(
                                  patch.sourceLabel,
                                  'sourceLabel',
                                  AgentMemoryLimits.maxSourceLabelChars,
                                ),
                        ),
                  sourceAgentRunId: Value(nextSourceAgentRunId),
                  sourceProjectFileId: Value(nextSourceProjectFileId),
                  sourceWorkspaceFileId: Value(nextSourceWorkspaceFileId),
                  provenanceJson: _nullableJsonValue(
                    patch.provenance,
                    patch.clearProvenance,
                    'provenance',
                    AgentMemoryLimits.maxProvenanceJsonBytes,
                  ),
                  confidence: patch.confidence == null
                      ? const Value.absent()
                      : Value(_confidence(patch.confidence!)),
                  confidenceReason:
                      patch.confidenceReason == null &&
                          !patch.clearConfidenceReason
                      ? const Value.absent()
                      : Value(
                          patch.clearConfidenceReason
                              ? null
                              : _optionalText(
                                  patch.confidenceReason,
                                  'confidenceReason',
                                  AgentMemoryLimits.maxConfidenceReasonChars,
                                ),
                        ),
                  includeInHydration: patch.includeInHydration == null
                      ? const Value.absent()
                      : Value(patch.includeInHydration!),
                  status: patch.status == null
                      ? const Value.absent()
                      : Value(patch.status!),
                  updatedAt: Value(DateTime.now()),
                  updatedBy: Value(_actor(actor)),
                  pendingSync: syncable
                      ? const Value(true)
                      : const Value.absent(),
                  localRevision: syncable
                      ? Value(current.localRevision + 1)
                      : const Value.absent(),
                ),
              );
      if (count != 1) {
        throw StateError('Agent memory $uuid changed during update');
      }
      if (syncable) {
        await _syncQueueManager?.enqueueAgentMemory(
          agentMemoryId: current.id,
          syncId: current.syncId,
          operation: SyncOperation.update,
        );
      }
      return getMemoryByUuid(current.memoryUuid);
    });
  }

  Future<bool> softDeleteMemory(String uuid, {String actor = 'user'}) {
    final safeUuid = _requiredIdentifier(
      uuid,
      'uuid',
      AgentMemoryLimits.maxUuidChars,
    );
    return _db.transaction(() async {
      final current = await getMemoryByUuid(safeUuid);
      if (current == null) return false;
      final syncable = isSyncableAgentMemoryType(current.type);
      final queueManager = _syncQueueManager;
      final deletePlan = syncable && queueManager != null
          ? await queueManager.prepareDeleteForEntity(
              entityType: 'agent_memory',
              entityId: current.id,
              localSyncId: current.syncId,
            )
          : (
              hardDelete: current.syncId == null || current.syncId!.isEmpty,
              syncId: current.syncId,
            );
      final shouldTombstone = syncable && !deletePlan.hardDelete;
      final now = DateTime.now();
      final count =
          await (_db.update(_db.agentMemories)..where(
                (t) =>
                    t.id.equals(current.id) &
                    t.isDeleted.equals(false) &
                    t.localRevision.equals(current.localRevision),
              ))
              .write(
                AgentMemoriesCompanion(
                  syncId: shouldTombstone
                      ? Value(deletePlan.syncId)
                      : const Value.absent(),
                  isDeleted: const Value(true),
                  deletedAt: Value(now),
                  deletedBy: Value(_actor(actor)),
                  updatedAt: Value(now),
                  updatedBy: Value(_actor(actor)),
                  pendingSync: shouldTombstone
                      ? const Value(true)
                      : const Value(false),
                  localRevision: shouldTombstone
                      ? Value(current.localRevision + 1)
                      : const Value.absent(),
                ),
              );
      if (count != 1) {
        throw StateError('Agent memory $uuid changed during deletion');
      }
      if (shouldTombstone) {
        await queueManager!.enqueueAgentMemory(
          agentMemoryId: current.id,
          syncId: deletePlan.syncId,
          operation: SyncOperation.delete,
        );
      }
      return true;
    });
  }

  Future<bool> restoreMemory(String uuid, {String actor = 'user'}) {
    final safeUuid = _requiredIdentifier(
      uuid,
      'uuid',
      AgentMemoryLimits.maxUuidChars,
    );
    return _db.transaction(() async {
      final current = await getMemoryByUuid(safeUuid, includeDeleted: true);
      if (current == null) return false;
      final syncable = isSyncableAgentMemoryType(current.type);
      final queueManager = _syncQueueManager;
      final hasServerIdentity =
          syncable &&
          queueManager != null &&
          current.syncId != null &&
          current.syncId!.isNotEmpty;

      if (hasServerIdentity) {
        // Server tombstones are immutable. A restore is a new logical memory
        // so every device can retain the old tombstone and accept the new row.
        final now = DateTime.now();
        final restoredId = await _db
            .into(_db.agentMemories)
            .insert(
              AgentMemoriesCompanion.insert(
                memoryUuid: _uuid.v4(),
                type: current.type,
                title: current.title,
                summary: current.summary,
                detailsJson: Value(current.detailsJson),
                scope: current.scope,
                projectId: Value(current.projectId),
                conversationId: Value(current.conversationId),
                sourceKind: Value(current.sourceKind),
                sourceLabel: Value(current.sourceLabel),
                sourceAgentRunId: Value(current.sourceAgentRunId),
                sourceProjectFileId: Value(current.sourceProjectFileId),
                sourceWorkspaceFileId: Value(current.sourceWorkspaceFileId),
                provenanceJson: Value(current.provenanceJson),
                confidence: Value(current.confidence),
                confidenceReason: Value(current.confidenceReason),
                isUserVisible: Value(current.isUserVisible),
                includeInHydration: Value(current.includeInHydration),
                status: Value(current.status),
                createdAt: Value(current.createdAt),
                updatedAt: Value(now),
                createdBy: Value(current.createdBy),
                updatedBy: Value(_actor(actor)),
                syncId: Value(_uuid.v4()),
                localRevision: const Value(1),
                pendingSync: const Value(true),
              ),
            );
        await queueManager.enqueueAgentMemory(
          agentMemoryId: restoredId,
          operation: SyncOperation.create,
        );
        return true;
      }

      final count =
          await (_db.update(_db.agentMemories)..where(
                (t) =>
                    t.id.equals(current.id) &
                    t.isDeleted.equals(true) &
                    t.localRevision.equals(current.localRevision),
              ))
              .write(
                AgentMemoriesCompanion(
                  isDeleted: const Value(false),
                  deletedAt: const Value(null),
                  deletedBy: const Value(null),
                  updatedAt: Value(DateTime.now()),
                  updatedBy: Value(_actor(actor)),
                  pendingSync: syncable
                      ? const Value(true)
                      : const Value.absent(),
                  localRevision: syncable
                      ? Value(current.localRevision + 1)
                      : const Value.absent(),
                ),
              );
      if (count != 1) {
        throw StateError('Agent memory $uuid changed during restore');
      }
      if (syncable) {
        await queueManager?.enqueueAgentMemory(
          agentMemoryId: current.id,
          syncId: current.syncId,
          operation: SyncOperation.update,
        );
      }
      return true;
    });
  }

  Future<List<AgentMemory>> listByProvenance({
    AgentMemorySourceKind? sourceKind,
    int? sourceAgentRunId,
    int? sourceProjectFileId,
    int? sourceWorkspaceFileId,
    bool includeDeleted = false,
    int? limit,
  }) {
    if (sourceKind == null &&
        sourceAgentRunId == null &&
        sourceProjectFileId == null &&
        sourceWorkspaceFileId == null) {
      throw ArgumentError('At least one provenance filter is required.');
    }
    return listMemories(
      AgentMemoryFilter(
        includeDeleted: includeDeleted,
        sourceKind: sourceKind,
        sourceAgentRunId: sourceAgentRunId,
        sourceProjectFileId: sourceProjectFileId,
        sourceWorkspaceFileId: sourceWorkspaceFileId,
      ),
      limit: limit,
    );
  }

  Future<List<AgentMemoryHydrationEntry>> hydrateForAgent(
    AgentMemoryHydrationScope scope,
    AgentMemoryHydrationLimits limits, {
    String? relevanceQuery,
  }) {
    return _db.transaction(() async {
      await _validateHydrationScope(scope);
      final limit = _safeLimit(
        limits.limit,
        max: AgentMemoryLimits.maxHydrationLimit,
      );
      final queryLimit = relevanceQuery == null
          ? limit
          : AgentMemoryLimits.maxListLimit;
      final candidateTokens = relevanceQuery == null
          ? const <String>[]
          : agentRelevanceTokens(relevanceQuery).take(24).toList();
      final query = _db.select(_db.agentMemories)
        ..where(
          (t) =>
              t.isDeleted.equals(false) &
              t.isUserVisible.equals(true) &
              t.includeInHydration.equals(true) &
              t.status.isInValues([AgentMemoryStatus.active]),
        )
        // The user profile is pinned separately below; keep it out of the
        // ranked pool so it never dupes or consumes a ranked slot.
        ..where((t) => t.type.isNotInValues([AgentMemoryType.profile]))
        ..where((t) => _hydrationScopePredicate(t, scope))
        ..orderBy([
          if (candidateTokens.isNotEmpty)
            (t) =>
                OrderingTerm.desc(memoryCandidateRelevance(t, candidateTokens)),
          (t) => OrderingTerm.desc(t.updatedAt),
          (t) => OrderingTerm.asc(t.title),
        ])
        ..limit(queryLimit);
      final rows = await query.get();
      final entries = rows
          .map(
            (row) => AgentMemoryHydrationEntry(
              type: row.type,
              title: row.title,
              summary: row.summary,
              scope: row.scope,
              status: row.status,
              confidence: row.confidence,
            ),
          )
          .toList(growable: false);
      final ranked = relevanceQuery == null
          ? entries
          : _rankRelevantHydrationEntries(
              entries,
              relevanceQuery,
            ).take(limit).toList(growable: false);

      final includesGlobal =
          scope.includeGlobal || scope.scope == AgentMemoryScope.global;
      if (!includesGlobal) return ranked;
      // Pin the PROFILE, then the ranked structured memories. The curated
      // digest is injected separately by the orchestrator when this resolved
      // scope includes global memory, so it is intentionally not pinned here
      // to avoid double-injecting it. The digest reuses type=profile so it is
      // already excluded from the ranked pool.
      final pinned = <AgentMemoryHydrationEntry>[];
      final profile = await getUserProfileMemory();
      if (profile != null &&
          profile.isUserVisible &&
          profile.includeInHydration &&
          profile.status == AgentMemoryStatus.active) {
        pinned.add(
          AgentMemoryHydrationEntry(
            type: profile.type,
            title: profile.title,
            summary: profile.summary,
            scope: profile.scope,
            status: profile.status,
            confidence: profile.confidence,
          ),
        );
      }
      if (pinned.isEmpty) return ranked;
      return [...pinned, ...ranked];
    });
  }

  Future<String> exportMemories(
    AgentMemoryExportFormat format,
    AgentMemoryFilter filter,
  ) async {
    final rows = await listMemories(
      filter,
      limit: AgentMemoryLimits.maxListLimit,
    );
    return switch (format) {
      AgentMemoryExportFormat.json => jsonEncode(
        rows.map(_memoryExportJson).toList(growable: false),
      ),
      AgentMemoryExportFormat.markdown => _memoryExportMarkdown(rows),
    };
  }

  SimpleSelectStatement<$AgentMemoriesTable, AgentMemory> _memoryQuery(
    AgentMemoryFilter filter, {
    int? limit,
  }) {
    final query = _db.select(_db.agentMemories);
    if (!filter.includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    if (filter.scopes != null && filter.scopes!.isNotEmpty) {
      query.where((t) => t.scope.isInValues(filter.scopes!.toList()));
    }
    if (filter.types != null && filter.types!.isNotEmpty) {
      query.where((t) => t.type.isInValues(filter.types!.toList()));
    }
    if (filter.statuses != null && filter.statuses!.isNotEmpty) {
      query.where((t) => t.status.isInValues(filter.statuses!.toList()));
    }
    if (filter.projectId != null) {
      query.where((t) => t.projectId.equals(filter.projectId!));
    }
    if (filter.conversationId != null) {
      query.where((t) => t.conversationId.equals(filter.conversationId!));
    }
    if (filter.includeInHydration != null) {
      query.where(
        (t) => t.includeInHydration.equals(filter.includeInHydration!),
      );
    }
    if (filter.sourceKind != null) {
      query.where((t) => t.sourceKind.isInValues([filter.sourceKind!]));
    }
    if (filter.sourceLabel != null) {
      query.where((t) => t.sourceLabel.equals(filter.sourceLabel!));
    }
    if (filter.sourceAgentRunId != null) {
      query.where((t) => t.sourceAgentRunId.equals(filter.sourceAgentRunId!));
    }
    if (filter.sourceProjectFileId != null) {
      query.where(
        (t) => t.sourceProjectFileId.equals(filter.sourceProjectFileId!),
      );
    }
    if (filter.sourceWorkspaceFileId != null) {
      query.where(
        (t) => t.sourceWorkspaceFileId.equals(filter.sourceWorkspaceFileId!),
      );
    }
    query.orderBy([
      (t) => OrderingTerm.desc(t.updatedAt),
      (t) => OrderingTerm.asc(t.title),
    ]);
    if (limit != null) {
      query.limit(_safeLimit(limit));
    }
    return query;
  }

  Expression<bool> _hydrationScopePredicate(
    $AgentMemoriesTable t,
    AgentMemoryHydrationScope scope,
  ) {
    Expression<bool>? predicate;
    void add(Expression<bool> next) {
      predicate = predicate == null ? next : predicate! | next;
    }

    if (scope.includeGlobal) {
      add(t.scope.isInValues([AgentMemoryScope.global]));
    }
    if (scope.scope == AgentMemoryScope.global) {
      add(t.scope.isInValues([AgentMemoryScope.global]));
    }
    if (scope.projectId != null) {
      add(
        t.scope.isInValues([AgentMemoryScope.project]) &
            t.projectId.equals(scope.projectId!),
      );
    }
    if (scope.conversationId != null) {
      add(
        t.scope.isInValues([AgentMemoryScope.conversation]) &
            t.conversationId.equals(scope.conversationId!),
      );
    }
    return predicate ?? t.id.equals(-1);
  }

  Future<_ValidatedMemoryScope> _validatedScope({
    required AgentMemoryScope scope,
    required int? projectId,
    required int? conversationId,
  }) async {
    switch (scope) {
      case AgentMemoryScope.global:
        if (projectId != null || conversationId != null) {
          throw ArgumentError(
            'Global memories cannot be scoped to project or conversation.',
          );
        }
        return const _ValidatedMemoryScope(scope: AgentMemoryScope.global);
      case AgentMemoryScope.project:
        if (projectId == null) {
          throw ArgumentError('Project memories require projectId.');
        }
        if (conversationId != null) {
          throw ArgumentError(
            'Project memories cannot include conversationId.',
          );
        }
        await _requireProject(projectId);
        return _ValidatedMemoryScope(
          scope: AgentMemoryScope.project,
          projectId: projectId,
        );
      case AgentMemoryScope.conversation:
        if (conversationId == null) {
          throw ArgumentError('Conversation memories require conversationId.');
        }
        final conversation = await _requireConversation(conversationId);
        if (projectId != null && conversation.projectId != projectId) {
          throw ArgumentError(
            'Conversation memory projectId must match the conversation.',
          );
        }
        return _ValidatedMemoryScope(
          scope: AgentMemoryScope.conversation,
          projectId: projectId,
          conversationId: conversationId,
        );
    }
  }

  Future<void> _validateHydrationScope(AgentMemoryHydrationScope scope) async {
    switch (scope.scope) {
      case AgentMemoryScope.global:
        if (scope.projectId != null || scope.conversationId != null) {
          throw ArgumentError('Global hydration cannot include scoped IDs.');
        }
        return;
      case AgentMemoryScope.project:
        if (scope.projectId == null) {
          throw ArgumentError('Project hydration requires projectId.');
        }
        await _requireProject(scope.projectId!);
        return;
      case AgentMemoryScope.conversation:
        if (scope.conversationId == null) {
          throw ArgumentError(
            'Conversation hydration requires conversationId.',
          );
        }
        final conversation = await _requireConversation(scope.conversationId!);
        if (scope.projectId != null &&
            conversation.projectId != scope.projectId) {
          throw ArgumentError(
            'Conversation hydration projectId must match the conversation.',
          );
        }
        return;
    }
  }

  int? _nextProjectId(AgentMemory current, AgentMemoryPatch patch) {
    if (patch.scope == AgentMemoryScope.global) return null;
    if (patch.scope == AgentMemoryScope.project) {
      return patch.projectId ?? current.projectId;
    }
    if (patch.scope == AgentMemoryScope.conversation) {
      return patch.clearProjectId ? null : patch.projectId ?? current.projectId;
    }
    if (patch.clearProjectId) return null;
    return patch.projectId ?? current.projectId;
  }

  int? _nextConversationId(AgentMemory current, AgentMemoryPatch patch) {
    if (patch.scope == AgentMemoryScope.global ||
        patch.scope == AgentMemoryScope.project) {
      return null;
    }
    if (patch.clearConversationId) return null;
    return patch.conversationId ?? current.conversationId;
  }

  Future<Project> _requireProject(int projectId) async {
    final project =
        await (_db.select(
              _db.projects,
            )..where((t) => t.id.equals(projectId) & t.isDeleted.equals(false)))
            .getSingleOrNull();
    if (project == null) {
      throw ArgumentError.value(projectId, 'projectId', 'Project not found.');
    }
    return project;
  }

  Future<Conversation> _requireConversation(int conversationId) async {
    final conversation =
        await (_db.select(_db.conversations)..where(
              (t) => t.id.equals(conversationId) & t.isDeleted.equals(false),
            ))
            .getSingleOrNull();
    if (conversation == null) {
      throw ArgumentError.value(
        conversationId,
        'conversationId',
        'Conversation not found.',
      );
    }
    return conversation;
  }

  Future<void> _validateSourceReferences({
    required int? sourceAgentRunId,
    required int? sourceProjectFileId,
    required int? sourceWorkspaceFileId,
  }) async {
    if (sourceAgentRunId != null) {
      final run = await (_db.select(
        _db.agentRuns,
      )..where((t) => t.id.equals(sourceAgentRunId))).getSingleOrNull();
      if (run == null) {
        throw ArgumentError.value(
          sourceAgentRunId,
          'sourceAgentRunId',
          'Agent run not found.',
        );
      }
    }
    if (sourceProjectFileId != null) {
      final file = await (_db.select(
        _db.projectFiles,
      )..where((t) => t.id.equals(sourceProjectFileId))).getSingleOrNull();
      if (file == null) {
        throw ArgumentError.value(
          sourceProjectFileId,
          'sourceProjectFileId',
          'Project file not found.',
        );
      }
    }
    if (sourceWorkspaceFileId != null) {
      final file = await (_db.select(
        _db.agentWorkspaceFiles,
      )..where((t) => t.id.equals(sourceWorkspaceFileId))).getSingleOrNull();
      if (file == null) {
        throw ArgumentError.value(
          sourceWorkspaceFileId,
          'sourceWorkspaceFileId',
          'Workspace file not found.',
        );
      }
    }
  }

  Value<String?> _nullableJsonValue(
    Map<String, dynamic>? value,
    bool clear,
    String fieldName,
    int maxBytes,
  ) {
    if (clear) return const Value(null);
    if (value == null) return const Value.absent();
    return Value(_jsonObject(value, fieldName, maxBytes));
  }

  String? _jsonObject(
    Map<String, dynamic>? value,
    String fieldName,
    int maxBytes,
  ) {
    if (value == null) return null;
    _validateJsonPrivacy(value, fieldName);
    final encoded = jsonEncode(value);
    final bytes = utf8.encode(encoded).length;
    if (bytes > maxBytes) {
      throw ArgumentError.value(bytes, fieldName, 'JSON exceeds size limit.');
    }
    return encoded;
  }

  static String _requiredText(String value, String fieldName, int maxChars) {
    final safe = _cleanText(value);
    if (safe.isEmpty) {
      throw ArgumentError.value(value, fieldName, 'Value is required.');
    }
    if (safe.length > maxChars) {
      throw ArgumentError.value(safe.length, fieldName, 'Value is too long.');
    }
    _validateTextPrivacy(safe, fieldName);
    return safe;
  }

  static String? _optionalText(String? value, String fieldName, int maxChars) {
    if (value == null) return null;
    final safe = _cleanText(value);
    if (safe.isEmpty) return null;
    if (safe.length > maxChars) {
      throw ArgumentError.value(safe.length, fieldName, 'Value is too long.');
    }
    _validateTextPrivacy(safe, fieldName);
    return safe;
  }

  static String _cleanText(String value) {
    return value
        .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), ' ')
        .trim();
  }

  static void _validateTextPrivacy(String value, String fieldName) {
    if (_containsUrlQuery(value)) {
      throw ArgumentError.value(fieldName, fieldName, 'URL queries rejected.');
    }
    if (_containsHostPath(value)) {
      throw ArgumentError.value(fieldName, fieldName, 'Host paths rejected.');
    }
  }

  static void _validateJsonPrivacy(Object? value, String fieldName) {
    if (value == null || value is num || value is bool) return;
    if (value is String) {
      _validateTextPrivacy(value, fieldName);
      final normalized = _normalizeSensitive(value);
      if (_sensitiveValueFragments.any(normalized.contains)) {
        throw ArgumentError.value(
          fieldName,
          fieldName,
          'Sensitive JSON values rejected.',
        );
      }
      return;
    }
    if (value is List) {
      for (final item in value) {
        _validateJsonPrivacy(item, fieldName);
      }
      return;
    }
    if (value is Map) {
      for (final entry in value.entries) {
        final key = entry.key.toString();
        final normalizedKey = _normalizeSensitive(key);
        if (_sensitiveKeyFragments.any(normalizedKey.contains)) {
          throw ArgumentError.value(
            key,
            fieldName,
            'Sensitive JSON keys rejected.',
          );
        }
        _validateJsonPrivacy(entry.value, fieldName);
      }
      return;
    }
    throw ArgumentError.value(
      fieldName,
      fieldName,
      'JSON-compatible values only.',
    );
  }

  static double _confidence(double value) {
    if (value < 0.0 || value > 1.0 || value.isNaN) {
      throw ArgumentError.value(
        value,
        'confidence',
        'Must be between 0 and 1.',
      );
    }
    return value;
  }

  static String _actor(String actor) {
    return _requiredIdentifier(actor, 'actor', AgentMemoryLimits.maxActorChars);
  }

  static String _requiredIdentifier(
    String value,
    String fieldName,
    int maxChars,
  ) {
    final safe = value.trim();
    if (safe.isEmpty || safe.length > maxChars) {
      throw ArgumentError.value(value, fieldName, 'Invalid identifier.');
    }
    if (!RegExp(r'^[A-Za-z0-9._:-]+$').hasMatch(safe)) {
      throw ArgumentError.value(value, fieldName, 'Invalid identifier.');
    }
    return safe;
  }

  static int _safeLimit(int limit, {int max = AgentMemoryLimits.maxListLimit}) {
    if (limit <= 0) return 1;
    return limit > max ? max : limit;
  }

  List<AgentMemoryHydrationEntry> _rankRelevantHydrationEntries(
    List<AgentMemoryHydrationEntry> entries,
    String relevanceQuery,
  ) {
    final queryTokens = agentRelevanceTokens(relevanceQuery);
    if (queryTokens.isEmpty) return const [];

    final scored = <_ScoredHydrationEntry>[];
    for (var index = 0; index < entries.length; index += 1) {
      final entry = entries[index];
      final score = _relevanceScorer.score(
        relevanceQuery,
        title: entry.title,
        content: entry.summary,
      );
      if (score > 0) {
        scored.add(_ScoredHydrationEntry(entry, score, index));
      }
    }

    scored.sort((left, right) {
      final scoreComparison = right.score.compareTo(left.score);
      if (scoreComparison != 0) return scoreComparison;
      final confidenceComparison = right.entry.confidence.compareTo(
        left.entry.confidence,
      );
      if (confidenceComparison != 0) return confidenceComparison;
      return left.index.compareTo(right.index);
    });
    return scored.map((item) => item.entry).toList(growable: false);
  }

  static Map<String, dynamic> _memoryExportJson(AgentMemory memory) {
    return {
      'type': memory.type.name,
      'title': memory.title,
      'summary': memory.summary,
      'scope': memory.scope.name,
      'sourceKind': _sourceKindStorageValue(memory.sourceKind),
      if (memory.sourceLabel != null) 'sourceLabel': memory.sourceLabel,
      'includeInHydration': memory.includeInHydration,
      'status': memory.status.name,
      'updatedAt': memory.updatedAt.toIso8601String(),
    };
  }

  static String _memoryExportMarkdown(List<AgentMemory> rows) {
    final buffer = StringBuffer();
    for (final memory in rows) {
      buffer
        ..writeln('## ${memory.title}')
        ..writeln()
        ..writeln('- Type: `${memory.type.name}`')
        ..writeln('- Scope: `${memory.scope.name}`')
        ..writeln(
          '- Source: `${_sourceKindStorageValue(memory.sourceKind)}'
          '${memory.sourceLabel == null ? '' : ': ${memory.sourceLabel}'}`',
        )
        ..writeln('- Status: `${memory.status.name}`')
        ..writeln(
          '- Agent context: `${memory.includeInHydration ? 'included' : 'excluded'}`',
        )
        ..writeln('- Updated: `${memory.updatedAt.toIso8601String()}`')
        ..writeln()
        ..writeln(memory.summary)
        ..writeln();
    }
    return buffer.toString().trimRight();
  }

  static bool _containsUrlQuery(String value) {
    for (final match in _urlPattern.allMatches(value)) {
      final uri = Uri.tryParse(match.group(0)!);
      if (uri != null && uri.hasQuery) return true;
    }
    return false;
  }

  static bool _containsHostPath(String value) {
    return _hostPathPattern.hasMatch(value);
  }

  static String _normalizeSensitive(String value) {
    return value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');
  }

  static String _sourceKindStorageValue(AgentMemorySourceKind sourceKind) {
    return sourceKind == AgentMemorySourceKind.imported
        ? 'import'
        : sourceKind.name;
  }

  static final RegExp _urlPattern = RegExp(r'https?://[^\s<>"]+');
  static final RegExp _hostPathPattern = RegExp(
    r'([A-Za-z]:[\\/][^\s<>"|]+|\\\\[^\s<>"|]+|/(Users|home|var|tmp|etc|mnt|Volumes)/[^\s<>"|]+)',
  );
  static const _sensitiveKeyFragments = {
    'prompt',
    'content',
    'body',
    'payload',
    'token',
    'secret',
    'password',
    'cookie',
    'rawpayload',
    'rawresult',
    'ocrtext',
    'extractedtext',
  };

  static const _sensitiveValueFragments = {
    'token',
    'secret',
    'password',
    'cookie',
    'rawpayload',
    'rawresult',
    'ocrtext',
    'extractedtext',
  };
}

class _ValidatedMemoryScope {
  const _ValidatedMemoryScope({
    required this.scope,
    this.projectId,
    this.conversationId,
  });

  final AgentMemoryScope scope;
  final int? projectId;
  final int? conversationId;
}

class _ScoredHydrationEntry {
  const _ScoredHydrationEntry(this.entry, this.score, this.index);

  final AgentMemoryHydrationEntry entry;
  final double score;
  final int index;
}
