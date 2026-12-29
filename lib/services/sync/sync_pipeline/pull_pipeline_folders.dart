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
import '../queue/held_conversation_deletes.dart';
import '../sync_queue_manager.dart';
import 'entity_pull_loop.dart';
import 'local_row_applier.dart';
import 'pull_pipeline_context.dart';

/// Folder identity, conflict, tombstone and flat-parent policy for the pull loop.
final class FolderPullSpec extends EntityPullSpec<Folder> {
  FolderPullSpec(super.context, this._localRows);

  final LocalRowApplier _localRows;
  PullContext get _context => context;
  AppDatabase get _db => context.db;
  SyncQueueManager get _queueManager => context.queueManager;

  @override
  String get entityType => 'folder';
  @override
  String get table => 'sync_folders';
  @override
  bool get encrypted => true;
  @override
  bool get completeTraceBeforeCursor => true;

  @override
  void traceQuery(
    DateTime? since,
    DateTime? querySince,
    PullWindow? v2Window,
    String? runId,
  ) {
    if (v2Window != null) {
      AppLogger.instance.event(
        LogEvents.syncEntityPullTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('folder'),
          'phase': LogValue.token('query'),
          'mode': LogValue.token('change_sequence'),
          'lowerSequence': LogValue.token(v2Window.lowerExclusive.toString()),
          'upperSequence': LogValue.token(v2Window.upperInclusive.toString()),
        },
      );
    } else if (querySince != null) {
      AppLogger.instance.event(
        LogEvents.syncEntityPullTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('folder'),
          'phase': LogValue.token('query'),
          'mode': LogValue.token('overlap'),
          'querySinceMs': LogValue.number(querySince.millisecondsSinceEpoch),
          if (since != null)
            'cursorMs': LogValue.number(since.millisecondsSinceEpoch),
        },
      );
    } else {
      AppLogger.instance.event(
        LogEvents.syncEntityPullTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('folder'),
          'phase': LogValue.token('query'),
          'mode': LogValue.token('all'),
        },
      );
    }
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
        'entityType': LogValue.token('folder'),
        'phase': LogValue.token('complete'),
        'total': LogValue.count(totalRemote),
      },
    );
  }

  @override
  void readMetadata(EntityPullRow row) {
    row.isDeleted = row.remote['is_deleted'] as bool? ?? false;
    row.revision = row.remote['revision'] as int? ?? 1;
  }

  @override
  Future<void> decrypt(EntityPullRow row) async {
    final remote = row.remote;
    final syncId = row.syncId;
    final revision = row.revision;
    row.data = await _context.encryption.decryptFolder(
      EncryptedSyncData(
        encryptedContent: remote['encrypted_data'] as String,
        nonce: remote['nonce'] as String,
      ),
      context: SyncCiphertextContext(
        ownerUserId: _context.requireOwner(),
        recordType: 'sync_folders',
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
  Future<Folder?> findLocal(String syncId) => (_db.select(
    _db.folders,
  )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();

  @override
  Future<EntityPullOutcome> apply(EntityPullRow row, String? runId) async {
    if (row.isDeleted) {
      row.step = 'tombstone';
      await _applyTombstone(row);
      return const EntityPullOutcome(applied: true);
    }
    row.step = 'lookup';
    return _applyLive(row, runId);
  }

  Future<void> _applyTombstone(EntityPullRow row) async {
    final syncId = row.syncId;
    final revision = row.revision;
    final serverUpdatedAt = row.serverUpdatedAt;
    final decryptedData = row.data;
    await _db.transaction(() async {
      _context.requireOwner();
      var existingFolder = await findLocal(syncId);
      var adoptedAttemptedCreate = false;
      if (existingFolder == null) {
        existingFolder = await _localRows.adoptAmbiguousCreate<Folder>(
          entityType: 'folder',
          remoteSyncId: syncId,
          remoteRevision: revision,
          loadCandidate: (entityId) => (_db.select(
            _db.folders,
          )..where((t) => t.id.equals(entityId))).getSingleOrNull(),
          payloadMatches: (candidate) async =>
              _localRows.folderPayloadMatches(candidate, decryptedData),
          bindLocalIdentity: (entityId) =>
              (_db.update(_db.folders)
                    ..where((t) => t.id.equals(entityId))
                    ..where((t) => t.syncId.isNull()))
                  .write(FoldersCompanion(syncId: Value(syncId))),
        );
        adoptedAttemptedCreate = existingFolder != null;
      }
      final queuedRevision = await _context.compareRevision(
        pendingSync: existingFolder?.pendingSync ?? false,
        entityType: 'folder',
        entityId: existingFolder?.id ?? -1,
        remoteRevision: revision,
      );
      final hasUnknownBase = queuedRevision.hasUnknownBase;
      final serverAdvancedBeyondBase = queuedRevision.serverAdvancedBeyondBase;
      if (existingFolder == null) return;
      final folderId = existingFolder.id;

      final equalRevisionIsNew =
          revision == existingFolder.localRevision &&
          (!existingFolder.isDeleted ||
              _context.isNewerThanPersistedSecond(
                serverUpdatedAt,
                existingFolder.syncedAt,
              ));
      final remoteWins =
          revision > existingFolder.localRevision ||
          hasUnknownBase ||
          serverAdvancedBeyondBase ||
          queuedRevision.isAttemptedCreate ||
          (existingFolder.pendingSync &&
              (!existingFolder.isDeleted ||
                  revision == existingFolder.localRevision)) ||
          equalRevisionIsNew;
      if (!remoteWins) return;

      if (existingFolder.pendingSync &&
          !existingFolder.isDeleted &&
          !adoptedAttemptedCreate) {
        await _localRows.createFolderConflictCopy(existingFolder);
        row.conflicts++;
      }
      if (existingFolder.pendingSync) {
        _context.requireOwner();
        await _queueManager.removeForEntity(
          entityType: 'folder',
          entityId: existingFolder.id,
        );
      }
      _context.requireOwner();
      await (_db.update(
        _db.folders,
      )..where((t) => t.id.equals(folderId))).write(
        FoldersCompanion(
          isDeleted: const Value(true),
          pendingSync: const Value(false),
          syncedAt: Value(serverUpdatedAt),
          localRevision: Value(revision),
        ),
      );
      _context.requireOwner();
      // A held delete keeps the folder its server copy is matched against.
      await (_db.update(_db.conversations)
            ..where((t) => t.folderId.equals(folderId))
            ..where((t) => t.id.isNotInQuery(heldConversationDeleteIds(_db))))
          .write(const ConversationsCompanion(folderId: Value(null)));
    });
  }

  Future<EntityPullOutcome> _applyLive(EntityPullRow row, String? runId) async {
    final syncId = row.syncId;
    final revision = row.revision;
    final serverUpdatedAt = row.serverUpdatedAt;
    final decryptedData = row.data;
    final outcome = await _db.transaction<({bool applied, bool created})>(
      () async {
        var existingFolder = await findLocal(syncId);
        if (existingFolder == null) row.step = 'adopt';
        existingFolder ??= await _localRows.adoptAmbiguousCreate<Folder>(
          entityType: 'folder',
          remoteSyncId: syncId,
          remoteRevision: revision,
          loadCandidate: (entityId) => (_db.select(
            _db.folders,
          )..where((t) => t.id.equals(entityId))).getSingleOrNull(),
          payloadMatches: (candidate) async =>
              _localRows.folderPayloadMatches(candidate, decryptedData),
          bindLocalIdentity: (entityId) =>
              (_db.update(_db.folders)
                    ..where((t) => t.id.equals(entityId))
                    ..where((t) => t.syncId.isNull()))
                  .write(FoldersCompanion(syncId: Value(syncId))),
        );
        final queuedRevision = await _context.compareRevision(
          pendingSync: existingFolder?.pendingSync ?? false,
          entityType: 'folder',
          entityId: existingFolder?.id ?? -1,
          remoteRevision: revision,
        );
        final hasUnknownBase = queuedRevision.hasUnknownBase;
        final serverAdvancedBeyondBase =
            queuedRevision.serverAdvancedBeyondBase;

        if (existingFolder == null) {
          row.step = 'insert';
          _context.requireOwner();
          await _createLocalFolder(
            syncId,
            decryptedData,
            revision,
            runId: runId,
          );
          return (applied: true, created: true);
        }
        if (existingFolder.isDeleted && existingFolder.pendingSync) {
          if (revision >= existingFolder.localRevision ||
              hasUnknownBase ||
              serverAdvancedBeyondBase ||
              queuedRevision.isAttemptedCreate) {
            _context.requireOwner();
            await (_db.update(
              _db.folders,
            )..where((t) => t.id.equals(existingFolder!.id))).write(
              FoldersCompanion(
                localRevision: Value(revision + 1),
                syncedAt: Value(serverUpdatedAt),
              ),
            );
            if (queuedRevision.isAttemptedCreate) {
              _context.requireOwner();
              await _queueManager.recoverAttemptedCreateAck(
                entityType: 'folder',
                entityId: existingFolder.id,
                operation: SyncOperation.delete,
                acknowledgedRevision: revision,
              );
            } else if (hasUnknownBase || serverAdvancedBeyondBase) {
              _context.requireOwner();
              await _queueManager.advanceEntityBaseRevisionAfterAck(
                entityType: 'folder',
                entityId: existingFolder.id,
                expectedBaseRevision: queuedRevision.baseRevision,
                acknowledgedRevision: revision,
              );
            }
          }
          return (applied: true, created: false);
        }
        if (queuedRevision.isAttemptedCreate &&
            !_localRows.folderPayloadMatches(existingFolder, decryptedData)) {
          _context.requireOwner();
          await _queueManager.recoverAttemptedCreateAck(
            entityType: 'folder',
            entityId: existingFolder.id,
            operation: SyncOperation.update,
            acknowledgedRevision: revision,
          );
          return (applied: false, created: false);
        }

        final equalRevisionIsNew =
            existingFolder.localRevision == revision &&
            (_context.isNewerThanPersistedSecond(
                  serverUpdatedAt,
                  existingFolder.syncedAt,
                ) ||
                !_localRows.folderPayloadMatches(
                  existingFolder,
                  decryptedData,
                ));
        final remoteWins =
            existingFolder.localRevision < revision ||
            hasUnknownBase ||
            serverAdvancedBeyondBase ||
            queuedRevision.isAttemptedCreate ||
            (existingFolder.pendingSync &&
                existingFolder.localRevision == revision) ||
            equalRevisionIsNew;
        if (!remoteWins) {
          return (applied: false, created: false);
        }
        if (existingFolder.pendingSync) {
          if (!_localRows.folderPayloadMatches(existingFolder, decryptedData)) {
            await _localRows.createFolderConflictCopy(existingFolder);
            row.conflicts++;
          }
          _context.requireOwner();
          await _queueManager.removeForEntity(
            entityType: 'folder',
            entityId: existingFolder.id,
          );
        }
        row.step = 'update';
        _context.requireOwner();
        await _updateLocalFolder(
          existingFolder.id,
          decryptedData,
          revision,
          serverUpdatedAt: serverUpdatedAt,
        );
        row.step = 'commit';
        return (applied: true, created: false);
      },
    );
    return EntityPullOutcome(
      applied: outcome.applied,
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
          'entityType': LogValue.token('folder'),
          'phase': LogValue.token('created_remote'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'revision': LogValue.number(revision),
        },
      );
    }
  }

  /// Create a new local folder from remote data
  Future<void> _createLocalFolder(
    String syncId,
    Map<String, dynamic> data,
    int revision, {
    String? runId,
  }) async {
    final folderName = data['name'] as String? ?? 'Unnamed Folder';
    _context.requireOwner();
    await _db
        .into(_db.folders)
        .insert(
          FoldersCompanion.insert(
            name: folderName,
            icon: Value(data['icon'] as String?),
            createdAt: Value(
              DateTime.tryParse(data['created_at'] ?? '') ?? DateTime.now(),
            ),
            updatedAt: Value(
              DateTime.tryParse(data['updated_at'] ?? '') ?? DateTime.now(),
            ),
            syncId: Value(syncId),
            syncedAt: Value(DateTime.now()),
            localRevision: Value(revision),
            pendingSync: const Value(false),
          ),
        );
    AppLogger.instance.event(
      LogEvents.syncEntityApplyObserved,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('folder'),
        'phase': LogValue.token('create'),
        'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        'revision': LogValue.number(revision),
      },
    );
  }

  /// Update an existing local folder with remote data.
  Future<void> _updateLocalFolder(
    int localId,
    Map<String, dynamic> data,
    int revision, {
    DateTime? serverUpdatedAt,
  }) async {
    _context.requireOwner();
    await (_db.update(_db.folders)..where((t) => t.id.equals(localId))).write(
      FoldersCompanion(
        name: Value(data['name'] as String? ?? 'Unnamed Folder'),
        icon: Value(data['icon'] as String?),
        updatedAt: Value(
          DateTime.tryParse(data['updated_at'] ?? '') ?? DateTime.now(),
        ),
        syncedAt: Value(serverUpdatedAt ?? DateTime.now()),
        localRevision: Value(revision),
        pendingSync: const Value(false),
      ),
    );
    AppLogger.instance.event(
      LogEvents.syncEntityApplyTrace,
      fields: {
        'entityType': LogValue.token('folder'),
        'phase': LogValue.token('update'),
        'rowRef': LogValue.ref(LogRef.rowId(localId)),
        'revision': LogValue.number(revision),
      },
    );
  }
}
