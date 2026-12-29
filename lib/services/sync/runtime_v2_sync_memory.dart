// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

extension _RuntimeV2SyncMemory on RuntimeV2SyncService {
  /// Memory's Home path is one lifetime at a time. Independent identities
  /// compete using the same edit clock/fingerprint as ordinary row edits;
  /// the loser becomes a terminal queued record on its own acknowledged base.
  /// Runs only in the final publication transaction after byte verification.
  Future<String?> _reserveMemoryArchive(
    WorkspaceFile occupant,
    String incomingSyncId,
    _RuntimeV2Remote incoming, {
    required int? incomingId,
  }) async {
    final local = await _currentRow('workspace_file', occupant.id);
    if (local == null) throw StateError('runtime_v2_memory_owner_unavailable');
    final localWins = _localIsNewer(local, incoming);
    final winnerAt = _runtimeV2RequiredDate(
      localWins ? local.payload['updated_at'] : incoming.payload['updated_at'],
      'updated_at',
    );
    if (!localWins) {
      await _retireMemoryLifetime(occupant, winnerAt);
      return occupant.path;
    }
    final data = incoming.payload;
    final fileUuid = _runtimeV2RequiredString(data, 'file_uuid');
    final retired = WorkspaceFilesCompanion(
      scope: const Value('home'),
      path: Value(occupant.path),
      name: Value(_runtimeV2RequiredString(data, 'name')),
      kind: Value(_runtimeV2RequiredString(data, 'kind')),
      mimeType: Value(data['mime_type'] as String?),
      sizeBytes: Value(data['size_bytes'] as int),
      contentHash: Value(data['content_hash'] as String?),
      storagePath: Value('unavailable/$fileUuid/retired.blob'),
      extractedText: const Value(null),
      metadata: Value(data['metadata'] as String?),
      updatedAt: Value(winnerAt),
      deletedAt: Value(winnerAt),
      deletedBy: const Value('sync'),
      isDeleted: const Value(true),
      syncDisposition: const Value('acknowledged'),
      localRevision: Value(incoming.revision + 1),
      pendingSync: const Value(true),
    );
    final id =
        incomingId ??
        await _db
            .into(_db.workspaceFiles)
            .insert(
              retired.copyWith(
                fileUuid: Value(fileUuid),
                syncId: Value(incomingSyncId),
                origin: Value(data['origin'] as String? ?? 'sync'),
                createdAt: Value(
                  _runtimeV2RequiredDate(data['created_at'], 'created_at'),
                ),
              ),
            );
    if (incomingId != null) {
      await (_db.update(
        _db.workspaceFiles,
      )..where((row) => row.id.equals(id))).write(retired);
    }
    await _recordMemoryCleanup(id, fileUuid);
    return null;
  }

  Future<void> _retireMemoryLifetime(
    WorkspaceFile loser,
    DateTime winnerAt,
  ) async {
    await (_db.update(
      _db.workspaceFiles,
    )..where((row) => row.id.equals(loser.id))).write(
      runtimeV2Edit(
        WorkspaceFilesCompanion(
          updatedAt: Value(winnerAt),
          deletedAt: Value(winnerAt),
          deletedBy: const Value('sync'),
          isDeleted: const Value(true),
          extractedText: const Value(null),
          pendingSync: const Value(true),
        ),
      ),
    );
    await _recordMemoryCleanup(loser.id, loser.fileUuid);
  }

  Future<void> _recordMemoryCleanup(int fileId, String uuid) async {
    await _db
        .into(_db.runtimeV2FileCleanupIntents)
        .insert(
          RuntimeV2FileCleanupIntentsCompanion.insert(fileUuid: uuid),
          mode: InsertMode.insertOrIgnore,
        );
    await (_db.delete(
      _db.workspaceFileRevisions,
    )..where((row) => row.fileId.equals(fileId))).go();
  }

  Future<void> _cleanupRetiredMemoryBytesOrThrow(
    WorkspaceStoragePaths storage,
  ) => deleteRetiredWorkspaceCleanupIntents(
    _db,
    storage: storage,
    requireCurrent: () {
      _owner();
    },
  );

  Future<RuntimeV2SyncOutcome> _cleanupRetiredMemoryBytes() async {
    // Normal phases without a durable retirement do not touch native paths.
    if ((await (_db.select(
      _db.runtimeV2FileCleanupIntents,
    )..limit(1)).get()).isEmpty) {
      return const RuntimeV2SyncOutcome();
    }
    try {
      await _cleanupRetiredMemoryBytesOrThrow(await _storage());
      return const RuntimeV2SyncOutcome();
    } on SyncOwnershipException {
      rethrow;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncPullDegraded,
        fields: {
          'entityType': LogValue.token('workspace_file'),
          'reason': LogValue.token('retired_plaintext_cleanup_pending'),
        },
        error: error,
      );
      return RuntimeV2SyncOutcome(
        failedCount: 1,
        quarantined: [
          SyncQuarantinedRow(
            entityType: 'workspace_file',
            syncRef: LogRef.uuid(null).token,
            step: 'runtime_cleanup',
            summary: 'retired_plaintext_cleanup_pending',
          ),
        ],
      );
    }
  }
}
