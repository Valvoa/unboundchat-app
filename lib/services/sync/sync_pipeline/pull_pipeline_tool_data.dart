// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart' show SyncOperation;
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

/// Identity, parent, conflict and tombstone policy for tool_data pulls.
final class ToolDataPullSpec extends EntityPullSpec<ToolDataData> {
  ToolDataPullSpec(super.context, this._localRows);

  final LocalRowApplier _localRows;
  PullContext get _context => context;
  AppDatabase get _db => context.db;
  SyncQueueManager get _queueManager => context.queueManager;
  Set<String> get _quarantinedConversationSyncIds =>
      context.quarantinedConversationSyncIds;

  @override
  String get entityType => 'tool_data';
  @override
  String get table => 'sync_tool_data';
  @override
  bool get encrypted => true;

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
        'entityType': LogValue.token('tool_data'),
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
        'entityType': LogValue.token('tool_data'),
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
        'entityType': LogValue.token('tool_data'),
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
  }

  @override
  Future<void> decrypt(EntityPullRow row) async {
    final remote = row.remote;
    final syncId = row.syncId;
    final revision = row.revision;
    row.data = await _context.encryption.decryptToolData(
      EncryptedSyncData(
        encryptedContent: remote['encrypted_data'] as String,
        nonce: remote['nonce'] as String,
      ),
      context: SyncCiphertextContext(
        ownerUserId: _context.requireOwner(),
        recordType: 'sync_tool_data',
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
  Future<ToolDataData?> findLocal(String syncId) => (_db.select(
    _db.toolData,
  )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();

  @override
  Future<EntityPullOutcome> apply(EntityPullRow row, String? runId) async {
    final syncId = row.syncId;
    final isDeleted = row.isDeleted;
    final revision = row.revision;
    final convSyncId = row.conversationSyncId;
    final serverUpdatedAt = row.serverUpdatedAt;
    final decrypted = row.data;
    if (isDeleted) {
      row.step = 'tombstone';
      await _db.transaction(() async {
        _context.requireOwner();
        var existing = await findLocal(syncId);
        var adoptedAttemptedCreate = false;
        if (existing == null && convSyncId != null) {
          final parent =
              await (_db.select(_db.conversations)
                    ..where((t) => t.syncId.equals(convSyncId))
                    ..where((t) => t.isDeleted.equals(false)))
                  .getSingleOrNull();
          if (parent != null) {
            existing = await _localRows.adoptAmbiguousCreate<ToolDataData>(
              entityType: 'tool_data',
              remoteSyncId: syncId,
              remoteRevision: revision,
              loadCandidate: (entityId) =>
                  (_db.select(_db.toolData)
                        ..where((t) => t.id.equals(entityId))
                        ..where((t) => t.conversationId.equals(parent.id)))
                      .getSingleOrNull(),
              payloadMatches: (candidate) async =>
                  _localRows.toolDataPayloadMatches(candidate, decrypted),
              bindLocalIdentity: (entityId) =>
                  (_db.update(_db.toolData)
                        ..where((t) => t.id.equals(entityId))
                        ..where((t) => t.syncId.isNull()))
                      .write(ToolDataCompanion(syncId: Value(syncId))),
            );
            adoptedAttemptedCreate = existing != null;
          }
        }
        final queuedRevision = await _context.compareRevision(
          pendingSync: existing?.pendingSync ?? false,
          entityType: 'tool_data',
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
          await _localRows.createToolDataConflictCopy(existing);
          row.conflicts++;
        }
        if (existing.pendingSync) {
          _context.requireOwner();
          await _queueManager.removeForEntity(
            entityType: 'tool_data',
            entityId: existing.id,
          );
        }
        _context.requireOwner();
        await (_db.delete(
          _db.toolData,
        )..where((t) => t.id.equals(existingId))).go();
      });
      return const EntityPullOutcome(applied: true);
    }

    final createdAtStr = decrypted['created_at'] as String?;
    final decUpdatedAtStr = decrypted['updated_at'] as String?;
    final createdAt = createdAtStr != null
        ? DateTime.tryParse(createdAtStr) ?? DateTime.now()
        : DateTime.now();
    final updatedAt = decUpdatedAtStr != null
        ? DateTime.tryParse(decUpdatedAtStr) ?? DateTime.now()
        : DateTime.now();

    row.step = 'lookup';
    final outcome = await _db
        .transaction<
          ({bool applied, bool created, String? parentError, int? parentId})
        >(() async {
          if (convSyncId == null) {
            return (
              applied: false,
              created: false,
              parentError: 'missing',
              parentId: null,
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
              parentError: 'not_found',
              parentId: null,
            );
          }

          var existing = await findLocal(syncId);
          if (existing == null) row.step = 'adopt';
          existing ??= await _localRows.adoptAmbiguousCreate<ToolDataData>(
            entityType: 'tool_data',
            remoteSyncId: syncId,
            remoteRevision: revision,
            loadCandidate: (entityId) =>
                (_db.select(_db.toolData)
                      ..where((t) => t.id.equals(entityId))
                      ..where((t) => t.conversationId.equals(conv.id)))
                    .getSingleOrNull(),
            payloadMatches: (candidate) async =>
                _localRows.toolDataPayloadMatches(candidate, decrypted),
            bindLocalIdentity: (entityId) =>
                (_db.update(_db.toolData)
                      ..where((t) => t.id.equals(entityId))
                      ..where((t) => t.syncId.isNull()))
                    .write(ToolDataCompanion(syncId: Value(syncId))),
          );
          final queuedRevision = await _context.compareRevision(
            pendingSync: existing?.pendingSync ?? false,
            entityType: 'tool_data',
            entityId: existing?.id ?? -1,
            remoteRevision: revision,
          );
          final hasUnknownBase = queuedRevision.hasUnknownBase;
          final serverAdvancedBeyondBase =
              queuedRevision.serverAdvancedBeyondBase;
          if (existing == null) {
            row.step = 'insert';
            _context.requireOwner();
            await _db
                .into(_db.toolData)
                .insert(
                  ToolDataCompanion.insert(
                    conversationId: conv.id,
                    category: decrypted['category'] as String? ?? 'unknown',
                    data: decrypted['data'] as String? ?? '{}',
                    tags: Value(decrypted['tags'] as String?),
                    createdAt: Value(createdAt),
                    updatedAt: Value(updatedAt),
                    syncId: Value(syncId),
                    localRevision: Value(revision),
                    pendingSync: const Value(false),
                  ),
                );
            return (
              applied: true,
              created: true,
              parentError: null,
              parentId: conv.id,
            );
          }
          if (existing.isDeleted && existing.pendingSync) {
            if (revision >= existing.localRevision ||
                hasUnknownBase ||
                serverAdvancedBeyondBase ||
                queuedRevision.isAttemptedCreate) {
              _context.requireOwner();
              await (_db.update(_db.toolData)
                    ..where((t) => t.id.equals(existing!.id)))
                  .write(ToolDataCompanion(localRevision: Value(revision + 1)));
              if (queuedRevision.isAttemptedCreate) {
                _context.requireOwner();
                await _queueManager.recoverAttemptedCreateAck(
                  entityType: 'tool_data',
                  entityId: existing.id,
                  operation: SyncOperation.delete,
                  acknowledgedRevision: revision,
                );
              } else if (hasUnknownBase || serverAdvancedBeyondBase) {
                _context.requireOwner();
                await _queueManager.advanceEntityBaseRevisionAfterAck(
                  entityType: 'tool_data',
                  entityId: existing.id,
                  expectedBaseRevision: queuedRevision.baseRevision,
                  acknowledgedRevision: revision,
                );
              }
            }
            return (
              applied: true,
              created: false,
              parentError: null,
              parentId: conv.id,
            );
          }
          if (queuedRevision.isAttemptedCreate &&
              !_localRows.toolDataPayloadMatches(existing, decrypted)) {
            _context.requireOwner();
            await _queueManager.recoverAttemptedCreateAck(
              entityType: 'tool_data',
              entityId: existing.id,
              operation: SyncOperation.update,
              acknowledgedRevision: revision,
            );
            return (
              applied: false,
              created: false,
              parentError: null,
              parentId: conv.id,
            );
          }
          final remoteWins =
              existing.localRevision < revision ||
              hasUnknownBase ||
              serverAdvancedBeyondBase ||
              queuedRevision.isAttemptedCreate ||
              (existing.pendingSync && existing.localRevision == revision);
          if (!remoteWins) {
            return (
              applied: false,
              created: false,
              parentError: null,
              parentId: conv.id,
            );
          }
          if (existing.pendingSync) {
            if (!_localRows.toolDataPayloadMatches(existing, decrypted)) {
              await _localRows.createToolDataConflictCopy(existing);
              row.conflicts++;
            }
            _context.requireOwner();
            await _queueManager.removeForEntity(
              entityType: 'tool_data',
              entityId: existing.id,
            );
          }
          row.step = 'update';
          _context.requireOwner();
          await (_db.update(
            _db.toolData,
          )..where((t) => t.id.equals(existing!.id))).write(
            ToolDataCompanion(
              category: Value(
                decrypted['category'] as String? ?? existing.category,
              ),
              data: Value(decrypted['data'] as String? ?? existing.data),
              tags: Value(decrypted['tags'] as String?),
              updatedAt: Value(updatedAt),
              localRevision: Value(revision),
              pendingSync: const Value(false),
            ),
          );
          row.step = 'commit';
          return (
            applied: true,
            created: false,
            parentError: null,
            parentId: conv.id,
          );
        });
    if (outcome.parentError != null) {
      if (convSyncId != null &&
          _quarantinedConversationSyncIds.contains(convSyncId)) {
        // Parent failed to apply this cycle — hold this row with it
        // instead of counting it pulled (which would advance the
        // watermark past it and drop it permanently).
        _context.quarantineRow(
          quarantine: row.quarantined,
          quarantinedBeforeRow: row.quarantinedBeforeRow,
          entityType: 'tool_data',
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
          'entityType': LogValue.token('tool_data'),
          'relation': LogValue.token('conversation'),
          'reason': LogValue.token(
            outcome.parentError == 'missing'
                ? 'parent_id_missing'
                : 'parent_not_found',
          ),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'parentRef': LogValue.ref(LogRef.uuid(convSyncId)),
        },
      );
    }
    return EntityPullOutcome(
      applied: outcome.parentError != null || outcome.applied,
      created: outcome.created,
      parentId: outcome.parentId,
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
          'entityType': LogValue.token('tool_data'),
          'phase': LogValue.token('create'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'parentRowRef': LogValue.ref(LogRef.rowId(outcome.parentId)),
          'revision': LogValue.number(revision),
        },
      );
    }
  }
}
