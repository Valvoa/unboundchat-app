// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

extension _RuntimeV2SyncGraph on RuntimeV2SyncService {
  /// The parent identity and every surviving reference change atomically.
  /// Acknowledged descendants use their own base; queued edits retain theirs.
  Future<void> _requeueRevivedGraph(
    String type,
    int id,
    String identity,
  ) async {
    DateTime reparentedAt(DateTime parentAt, DateTime childAt) {
      // Changing the parent reference changes the child's payload. Preserve
      // the causally newer parent edit when weighing old-parent tombstones,
      // while an independently newer remote child remains a real conflict.
      final now = DateTime.now().toUtc();
      final afterChild = childAt.add(const Duration(microseconds: 1));
      final afterParent = parentAt.isAfter(afterChild) ? parentAt : afterChild;
      return now.isAfter(afterParent) ? now : afterParent;
    }

    if (type == 'agent_skill') {
      final parent = await (_db.select(
        _db.agentSkills,
      )..where((row) => row.id.equals(id))).getSingle();
      final children =
          await (_db.select(_db.agentSkillFiles)..where(
                (row) => row.skillId.equals(id) & row.isDeleted.equals(false),
              ))
              .get();
      for (final child in children) {
        await (_db.update(
          _db.agentSkillFiles,
        )..where((row) => row.id.equals(child.id))).write(
          runtimeV2Edit(
            AgentSkillFilesCompanion(
              pendingSync: const Value(true),
              updatedAt: Value(reparentedAt(parent.updatedAt, child.updatedAt)),
            ),
          ),
        );
      }
    } else if (type == 'project') {
      final parent = await (_db.select(
        _db.projects,
      )..where((row) => row.id.equals(id))).getSingle();
      if (parent.legacyFolderId case final folderId?) {
        // The runtime head owns this shared cloud folder identity. Its legacy
        // mirror must not publish an unrelated stale folder payload afterward.
        await (_db.update(
          _db.folders,
        )..where((row) => row.id.equals(folderId))).write(
          FoldersCompanion(
            syncId: Value(identity),
            localRevision: const Value(1),
            syncedAt: const Value(null),
            pendingSync: const Value(false),
          ),
        );
        await (_db.delete(_db.syncQueue)..where(
              (row) =>
                  row.entityType.equals('folder') &
                  row.entityId.equals(folderId),
            ))
            .go();
      }
      final queue = SyncQueueManager(_db);
      final conversations =
          await (_db.select(_db.conversations)..where(
                (row) => row.projectId.equals(id) & row.isDeleted.equals(false),
              ))
              .get();
      for (final child in conversations) {
        await (_db.update(
          _db.conversations,
        )..where((row) => row.id.equals(child.id))).write(
          runtimeV2Edit(
            ConversationsCompanion(
              pendingSync: const Value(true),
              updatedAt: Value(reparentedAt(parent.updatedAt, child.updatedAt)),
            ),
          ),
        );
        await queue.enqueue(
          entityType: 'conversation',
          entityId: child.id,
          syncId: child.syncId,
          operation: child.syncId == null
              ? SyncOperation.create
              : SyncOperation.update,
        );
      }
      final memories =
          await (_db.select(_db.agentMemories)..where(
                (row) =>
                    row.projectId.equals(id) &
                    row.isDeleted.equals(false) &
                    (row.syncId.isNotNull() | row.pendingSync.equals(true)),
              ))
              .get();
      for (final child in memories) {
        await (_db.update(
          _db.agentMemories,
        )..where((row) => row.id.equals(child.id))).write(
          runtimeV2Edit(
            AgentMemoriesCompanion(
              pendingSync: const Value(true),
              updatedAt: Value(reparentedAt(parent.updatedAt, child.updatedAt)),
            ),
          ),
        );
        await queue.enqueue(
          entityType: 'agent_memory',
          entityId: child.id,
          syncId: child.syncId,
          operation: child.syncId == null
              ? SyncOperation.create
              : SyncOperation.update,
        );
      }
      final files =
          await (_db.select(_db.workspaceFiles)..where(
                (row) =>
                    row.projectId.equals(id) &
                    row.isDeleted.equals(false) &
                    (row.syncId.isNotNull() | row.pendingSync.equals(true)) &
                    row.syncDisposition.isNotIn(['localOnly', 'detached']),
              ))
              .get();
      for (final child in files) {
        await (_db.update(
          _db.workspaceFiles,
        )..where((row) => row.id.equals(child.id))).write(
          runtimeV2Edit(
            WorkspaceFilesCompanion(
              pendingSync: const Value(true),
              updatedAt: Value(reparentedAt(parent.updatedAt, child.updatedAt)),
            ),
          ),
        );
      }
    }
  }
}
