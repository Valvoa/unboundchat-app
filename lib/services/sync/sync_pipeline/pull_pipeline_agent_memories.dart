// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart'
    show SyncOperation, AgentMemoryScope;
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sync_encryption_service.dart';
import '../sync_log.dart';
import '../sync_queue_manager.dart';
import '../sync_service.dart' show SyncResult;
import 'entity_pull_loop.dart';
import 'local_row_applier.dart';
import 'pull_pipeline_context.dart';

/// Identity, parent, conflict and tombstone policy for agent_memory pulls.
final class AgentMemoryPullSpec extends EntityPullSpec<AgentMemory> {
  AgentMemoryPullSpec(super.context, this._localRows);

  final LocalRowApplier _localRows;
  PullContext get _context => context;
  AppDatabase get _db => context.db;
  SyncQueueManager get _queueManager => context.queueManager;
  Set<String> get _quarantinedConversationSyncIds =>
      context.quarantinedConversationSyncIds;

  @override
  String get entityType => 'agent_memory';
  @override
  String get table => 'sync_agent_memories';
  @override
  bool get encrypted => true;
  @override
  bool get abortOnRowTimeout => true;

  @override
  void traceQuery(
    DateTime? since,
    DateTime? querySince,
    PullWindow? v2Window,
    String? runId,
  ) {
    AppLogger.instance.event(
      LogEvents.syncEntityPullTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('agent_memory'),
        'phase': LogValue.token('query'),
        'mode': LogValue.token(
          v2Window != null
              ? 'change_sequence'
              : since != null
              ? 'timestamp'
              : 'all',
        ),
        if (since != null)
          'cursorMs': LogValue.number(since.millisecondsSinceEpoch),
      },
    );
  }

  @override
  void traceComplete(
    int pulled,
    int totalRemote,
    int conflicts,
    String? runId,
  ) {
    AppLogger.instance.event(
      LogEvents.syncEntityPullTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('agent_memory'),
        'phase': LogValue.token('complete'),
        'pulled': LogValue.count(pulled),
        'conflicts': LogValue.count(conflicts),
      },
    );
  }

  @override
  SyncResult failed(Object e, String? runId) {
    AppLogger.instance.event(
      LogEvents.syncEntityPullFailed,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('agent_memory'),
      },
      error: SyncLog.unwrapCause(e),
      localErrorDetail: true,
    );
    return SyncResult.failure(SyncLog.errorSummary(e), cause: e);
  }

  @override
  void readMetadata(EntityPullRow row) {
    final remote = row.remote;
    row.isDeleted = remote['is_deleted'] as bool? ?? false;
    row.revision = remote['revision'] as int? ?? 1;
    row.conversationSyncId = remote['conversation_sync_id'] as String?;
    row.projectSyncId = remote['project_sync_id'] as String?;
  }

  @override
  Future<void> decrypt(EntityPullRow row) async {
    final remote = row.remote;
    final syncId = row.syncId;
    final revision = row.revision;
    row.data = await _context.encryption.decryptAgentMemory(
      EncryptedSyncData(
        encryptedContent: remote['encrypted_data'] as String,
        nonce: remote['nonce'] as String,
      ),
      context: SyncCiphertextContext(
        ownerUserId: _context.requireOwner(),
        recordType: 'sync_agent_memories',
        recordId: syncId,
        revision: revision,
      ),
    );
    // One successful decrypt proves the session key; later crypto
    // failures are per-row damage, not a wrong passphrase.
    _context.sessionKeyProven = true;
    _context.requireOwner();
  }

  @override
  Future<AgentMemory?> findLocal(String syncId) => (_db.select(
    _db.agentMemories,
  )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();

  @override
  Future<EntityPullOutcome> apply(EntityPullRow row, String? runId) async {
    final syncId = row.syncId;
    final isDeleted = row.isDeleted;
    final revision = row.revision;
    final convSyncId = row.conversationSyncId;
    final serverUpdatedAt = row.serverUpdatedAt;
    final decrypted = row.data;
    final projectSyncId = row.projectSyncId;
    final scope = _localRows.agentMemoryScope(decrypted['scope'] as String?);
    if (isDeleted) {
      row.step = 'tombstone';
      await _db.transaction(() async {
        _context.requireOwner();
        var existing = await findLocal(syncId);
        var adoptedAttemptedCreate = false;
        if (existing == null) {
          int? conversationId;
          int? projectId;
          var parentsResolved = true;
          if (scope == AgentMemoryScope.conversation) {
            final conversation = convSyncId == null
                ? null
                : await (_db.select(_db.conversations)
                        ..where((t) => t.syncId.equals(convSyncId))
                        ..where((t) => t.isDeleted.equals(false)))
                      .getSingleOrNull();
            if (conversation == null) {
              parentsResolved = false;
            } else {
              conversationId = conversation.id;
            }
          } else if (scope == AgentMemoryScope.project) {
            final project = projectSyncId == null
                ? null
                : await (_db.select(_db.projects)
                        ..where((t) => t.syncId.equals(projectSyncId))
                        ..where((t) => t.isDeleted.equals(false)))
                      .getSingleOrNull();
            if (project == null) {
              parentsResolved = false;
            } else {
              projectId = project.id;
            }
          }
          if (parentsResolved) {
            existing = await _localRows.adoptAmbiguousCreate<AgentMemory>(
              entityType: 'agent_memory',
              remoteSyncId: syncId,
              remoteRevision: revision,
              loadCandidate: (entityId) =>
                  (_db.select(_db.agentMemories)
                        ..where((t) => t.id.equals(entityId))
                        ..where(
                          (t) => conversationId == null
                              ? t.conversationId.isNull()
                              : t.conversationId.equals(conversationId),
                        )
                        ..where(
                          (t) => projectId == null
                              ? t.projectId.isNull()
                              : t.projectId.equals(projectId),
                        ))
                      .getSingleOrNull(),
              payloadMatches: (candidate) async =>
                  _localRows.agentMemoryPayloadMatches(
                    candidate,
                    decrypted,
                    ignoreDeleteAudit: true,
                  ),
              bindLocalIdentity: (entityId) =>
                  (_db.update(_db.agentMemories)
                        ..where((t) => t.id.equals(entityId))
                        ..where((t) => t.syncId.isNull()))
                      .write(AgentMemoriesCompanion(syncId: Value(syncId))),
            );
            adoptedAttemptedCreate = existing != null;
          }
        }
        if (existing == null) {
          row.step = 'identity-bind';
          existing = await _localRows.bindAgentMemoryIdentityByUuid(
            syncId: syncId,
            memoryUuid: decrypted['memory_uuid'] as String,
            runId: runId,
          );
          if (existing != null) row.step = 'tombstone';
        }
        final queuedRevision = await _context.compareRevision(
          pendingSync: existing?.pendingSync ?? false,
          entityType: 'agent_memory',
          entityId: existing?.id ?? -1,
          remoteRevision: revision,
        );
        final hasUnknownBase = queuedRevision.hasUnknownBase;
        final serverAdvancedBeyondBase =
            queuedRevision.serverAdvancedBeyondBase;
        if (existing == null) return;
        final existingId = existing.id;
        final remoteWins =
            revision >= existing.localRevision ||
            hasUnknownBase ||
            serverAdvancedBeyondBase ||
            queuedRevision.isAttemptedCreate ||
            (existing.pendingSync && !existing.isDeleted);
        if (!remoteWins) return;

        if (existing.pendingSync &&
            !existing.isDeleted &&
            !adoptedAttemptedCreate) {
          await _localRows.createAgentMemoryConflictCopy(existing);
          row.conflicts++;
        }
        if (existing.pendingSync) {
          _context.requireOwner();
          await _queueManager.removeForEntity(
            entityType: 'agent_memory',
            entityId: existing.id,
          );
        }
        _context.requireOwner();
        await (_db.update(
          _db.agentMemories,
        )..where((t) => t.id.equals(existingId))).write(
          AgentMemoriesCompanion(
            // Old clients sent tombstones with the original text.
            // Keep only the identity and deletion/sync audit here.
            title: const Value(''),
            summary: const Value(''),
            detailsJson: const Value(null),
            sourceLabel: const Value(null),
            provenanceJson: const Value(null),
            confidenceReason: const Value(null),
            includeInHydration: const Value(false),
            isDeleted: const Value(true),
            pendingSync: const Value(false),
            updatedAt: Value(serverUpdatedAt),
            localRevision: Value(revision),
          ),
        );
      });
      return const EntityPullOutcome(applied: true);
    }

    row.step = 'lookup';
    final outcome = await _db
        .transaction<({bool applied, bool created, String? parentError})>(
          () async {
            int? conversationId;
            int? projectId;
            if (scope == AgentMemoryScope.conversation) {
              if (convSyncId == null) {
                return (
                  applied: false,
                  created: false,
                  parentError: 'conversation id missing',
                );
              }
              final conv =
                  await (_db.select(_db.conversations)
                        ..where((t) => t.syncId.equals(convSyncId))
                        ..where((t) => t.isDeleted.equals(false)))
                      .getSingleOrNull();
              if (conv == null) {
                return (
                  applied: false,
                  created: false,
                  parentError: 'parent conversation not found',
                );
              }
              conversationId = conv.id;
            } else if (scope == AgentMemoryScope.project) {
              final project = projectSyncId == null
                  ? null
                  : await (_db.select(_db.projects)
                          ..where((t) => t.syncId.equals(projectSyncId))
                          ..where((t) => t.isDeleted.equals(false)))
                        .getSingleOrNull();
              if (project == null) {
                return (
                  applied: false,
                  created: false,
                  parentError: 'parent project not found',
                );
              }
              projectId = project.id;
            }

            var existing = await findLocal(syncId);
            if (existing == null) row.step = 'adopt';
            existing ??= await _localRows.adoptAmbiguousCreate<AgentMemory>(
              entityType: 'agent_memory',
              remoteSyncId: syncId,
              remoteRevision: revision,
              loadCandidate: (entityId) =>
                  (_db.select(_db.agentMemories)
                        ..where((t) => t.id.equals(entityId))
                        ..where(
                          (t) => conversationId == null
                              ? t.conversationId.isNull()
                              : t.conversationId.equals(conversationId),
                        )
                        ..where(
                          (t) => projectId == null
                              ? t.projectId.isNull()
                              : t.projectId.equals(projectId),
                        ))
                      .getSingleOrNull(),
              payloadMatches: (candidate) async =>
                  _localRows.agentMemoryPayloadMatches(candidate, decrypted),
              bindLocalIdentity: (entityId) =>
                  (_db.update(_db.agentMemories)
                        ..where((t) => t.id.equals(entityId))
                        ..where((t) => t.syncId.isNull()))
                      .write(AgentMemoriesCompanion(syncId: Value(syncId))),
            );
            if (existing == null) {
              row.step = 'identity-bind';
              existing = await _localRows.bindAgentMemoryIdentityByUuid(
                syncId: syncId,
                memoryUuid: decrypted['memory_uuid'] as String,
                runId: runId,
              );
              if (existing != null) row.step = 'lookup';
            }
            final queuedRevision = await _context.compareRevision(
              pendingSync: existing?.pendingSync ?? false,
              entityType: 'agent_memory',
              entityId: existing?.id ?? -1,
              remoteRevision: revision,
            );
            final hasUnknownBase = queuedRevision.hasUnknownBase;
            final serverAdvancedBeyondBase =
                queuedRevision.serverAdvancedBeyondBase;
            if (existing == null) {
              row.step = 'insert';
              _context.requireOwner();
              await _localRows.createLocalAgentMemory(
                syncId,
                decrypted,
                revision,
                scope: scope,
                projectId: projectId,
                conversationId: conversationId,
                runId: runId,
              );
              return (applied: true, created: true, parentError: null);
            }
            if (existing.isDeleted && existing.pendingSync) {
              if (revision >= existing.localRevision ||
                  hasUnknownBase ||
                  serverAdvancedBeyondBase ||
                  queuedRevision.isAttemptedCreate) {
                _context.requireOwner();
                await (_db.update(
                  _db.agentMemories,
                )..where((t) => t.id.equals(existing!.id))).write(
                  AgentMemoriesCompanion(
                    localRevision: Value(revision + 1),
                    updatedAt: Value(serverUpdatedAt),
                  ),
                );
                if (queuedRevision.isAttemptedCreate) {
                  _context.requireOwner();
                  await _queueManager.recoverAttemptedCreateAck(
                    entityType: 'agent_memory',
                    entityId: existing.id,
                    operation: SyncOperation.delete,
                    acknowledgedRevision: revision,
                  );
                } else if (hasUnknownBase || serverAdvancedBeyondBase) {
                  _context.requireOwner();
                  await _queueManager.advanceEntityBaseRevisionAfterAck(
                    entityType: 'agent_memory',
                    entityId: existing.id,
                    expectedBaseRevision: queuedRevision.baseRevision,
                    acknowledgedRevision: revision,
                  );
                }
              }
              return (applied: true, created: false, parentError: null);
            }
            if (queuedRevision.isAttemptedCreate &&
                !_localRows.agentMemoryPayloadMatches(existing, decrypted)) {
              _context.requireOwner();
              await _queueManager.recoverAttemptedCreateAck(
                entityType: 'agent_memory',
                entityId: existing.id,
                operation: SyncOperation.update,
                acknowledgedRevision: revision,
              );
              return (applied: false, created: false, parentError: null);
            }
            final remoteWins =
                existing.localRevision < revision ||
                hasUnknownBase ||
                serverAdvancedBeyondBase ||
                queuedRevision.isAttemptedCreate ||
                (existing.pendingSync && existing.localRevision == revision);
            if (!remoteWins) {
              return (applied: false, created: false, parentError: null);
            }
            if (existing.pendingSync) {
              if (!_localRows.agentMemoryPayloadMatches(existing, decrypted)) {
                await _localRows.createAgentMemoryConflictCopy(existing);
                row.conflicts++;
              }
              _context.requireOwner();
              await _queueManager.removeForEntity(
                entityType: 'agent_memory',
                entityId: existing.id,
              );
            }
            row.step = 'update';
            _context.requireOwner();
            await _localRows.updateLocalAgentMemory(
              existing.id,
              syncId,
              decrypted,
              revision,
              scope: scope,
              projectId: projectId,
              conversationId: conversationId,
            );
            row.step = 'commit';
            return (applied: true, created: false, parentError: null);
          },
        );
    if (outcome.parentError != null) {
      if (scope == AgentMemoryScope.project) {
        final parent = projectSyncId == null
            ? null
            : await (_db.select(_db.projects)
                    ..where((t) => t.syncId.equals(projectSyncId)))
                  .getSingleOrNull();
        var parentDeleted = parent?.isDeleted == true;
        if (parent == null && projectSyncId != null) {
          // Runtime tombstones need not materialize a local project.
          final remoteParent = await _context.boundedPullRead(
            _context.supabase
                .from('sync_folders')
                .select('is_deleted')
                .eq('user_id', _context.requireOwner())
                .eq('sync_id', projectSyncId)
                .maybeSingle(),
            entityType: 'project',
            operationName: 'memory_parent_probe',
          );
          _context.requireOwner();
          parentDeleted = remoteParent?['is_deleted'] == true;
        }
        // Runtime parents apply before legacy memories. Only a known
        // tombstone makes this dependency terminal; absence can mean
        // the live project failed to apply and must be retried.
        if (!parentDeleted) {
          _context.quarantineRow(
            quarantine: row.quarantined,
            quarantinedBeforeRow: row.quarantinedBeforeRow,
            entityType: 'agent_memory',
            syncId: syncId,
            step: 'deferred_parent',
            error: StateError('project parent not applied'),
            serverUpdatedAt: serverUpdatedAt,
            runId: runId,
          );
          return const EntityPullOutcome(
            applied: false,
            advanceWatermark: false,
          );
        }
      }
      if (convSyncId != null &&
          _quarantinedConversationSyncIds.contains(convSyncId)) {
        // Parent failed to apply this cycle — hold this row with it
        // instead of counting it pulled.
        _context.quarantineRow(
          quarantine: row.quarantined,
          quarantinedBeforeRow: row.quarantinedBeforeRow,
          entityType: 'agent_memory',
          syncId: syncId,
          step: 'parent-quarantined',
          error: StateError('parent conversation quarantined this cycle'),
          serverUpdatedAt: serverUpdatedAt,
          runId: runId,
        );
        return const EntityPullOutcome(applied: false, advanceWatermark: false);
      }
      AppLogger.instance.event(
        LogEvents.syncParentResolutionDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('agent_memory'),
          'relation': LogValue.token(scope.name),
          'reason': LogValue.token('parent_tombstoned_or_absent'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'parentRef': LogValue.ref(LogRef.uuid(projectSyncId ?? convSyncId)),
        },
      );
    }
    return EntityPullOutcome(
      applied: outcome.parentError != null || outcome.applied,
      created: outcome.created,
    );
  }

  @override
  void afterProgress(
    EntityPullRow row,
    EntityPullOutcome outcome,
    String? runId,
  ) {
    final syncId = row.syncId;
    final revision = row.revision;
    if (outcome.created) {
      AppLogger.instance.event(
        LogEvents.syncEntityApplyTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('agent_memory'),
          'phase': LogValue.token('create'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'revision': LogValue.number(revision),
        },
      );
    }
  }
}
