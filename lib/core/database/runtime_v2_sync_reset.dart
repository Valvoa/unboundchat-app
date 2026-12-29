// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import 'database.dart';
import 'runtime_v2_sync_identity.dart';

extension RuntimeV2SyncReset on AppDatabase {
  /// Preserve bytes without upload authority before deleting their parents.
  /// The reserved, per-file recovery path avoids Home path collisions.
  Future<void> discardRuntimeV2SyncableState() async {
    await delete(conversationPreferences).go();
    final files = await select(workspaceFiles).get();
    for (final file in files) {
      final protected =
          !file.isDeleted &&
          (file.syncDisposition == 'detached' ||
              file.syncDisposition == 'localOnly');
      if (!protected) {
        await into(runtimeV2FileCleanupIntents).insert(
          RuntimeV2FileCleanupIntentsCompanion.insert(fileUuid: file.fileUuid),
          mode: InsertMode.insertOrIgnore,
        );
        await (delete(
          workspaceFiles,
        )..where((row) => row.id.equals(file.id))).go();
      } else if (file.scope != 'home') {
        await (update(
          workspaceFiles,
        )..where((row) => row.id.equals(file.id))).write(
          WorkspaceFilesCompanion(
            scope: const Value('home'),
            projectId: const Value(null),
            conversationId: const Value(null),
            attachmentId: const Value(null),
            path: Value('recovered/${file.fileUuid}/${file.name}'),
            syncId: const Value(null),
            pendingSync: const Value(false),
            localRevision: const Value(0),
          ),
        );
      }
    }
    await delete(runtimeV2SyncAliases).go();
    await (delete(tasks)..where(
          (row) => row.syncId.isNotNull() | row.pendingSync.equals(true),
        ))
        .go();
    await (delete(agentSkills)..where(
          (row) => row.syncId.isNotNull() | row.pendingSync.equals(true),
        ))
        .go();
  }

  Future<void> discardRuntimeV2ProjectsAfterConversations() async {
    // A legacy project vault owns independent local bytes and remains local.
    // Its remote metadata identity is detached, never silently re-enqueued.
    final vaultProjects = selectOnly(projectFiles)
      ..addColumns([projectFiles.projectId]);
    await (update(
      projects,
    )..where((row) => row.id.isInQuery(vaultProjects))).write(
      const ProjectsCompanion(
        syncId: Value(null),
        localRevision: Value(0),
        pendingSync: Value(false),
      ),
    );
    final discardedProjects = selectOnly(projects)
      ..addColumns([projects.id])
      ..where(
        (projects.syncId.isNotNull() | projects.pendingSync.equals(true)) &
            projects.id.isInQuery(vaultProjects).not(),
      );
    await (update(conversations)
          ..where((row) => row.projectId.isInQuery(discardedProjects)))
        .write(const ConversationsCompanion(projectId: Value(null)));
    await (delete(projects)..where(
          (row) =>
              (row.syncId.isNotNull() | row.pendingSync.equals(true)) &
              row.id.isInQuery(vaultProjects).not(),
        ))
        .go();
  }

  /// Explicit device-wins authority covers the whole retained runtime graph.
  /// Device-only blobs remain excluded; stock identities retain their stable
  /// namespace while every revision/base belongs to the new server generation.
  Future<void> resetRuntimeV2SyncIdentities() async {
    await delete(runtimeV2SyncAliases).go();
    await update(projects).write(
      const ProjectsCompanion(
        syncId: Value(null),
        localRevision: Value(1),
        pendingSync: Value(true),
      ),
    );
    final heads = await select(agentSkills).get();
    for (final head in heads) {
      final canonical = head.bundledKey == null
          ? null
          : bundledSkillSyncId(head.bundledKey!);
      await (update(agentSkills)..where((row) => row.id.equals(head.id))).write(
        AgentSkillsCompanion(
          syncId: Value(canonical),
          localRevision: const Value(1),
          pendingSync: Value(!head.isDeleted),
        ),
      );
      final files = await (select(
        agentSkillFiles,
      )..where((row) => row.skillId.equals(head.id))).get();
      for (final file in files) {
        await (update(
          agentSkillFiles,
        )..where((row) => row.id.equals(file.id))).write(
          AgentSkillFilesCompanion(
            syncId: Value(
              canonical == null
                  ? null
                  : bundledSkillFileSyncId(canonical, file.path),
            ),
            localRevision: const Value(1),
            pendingSync: Value(!head.isDeleted && !file.isDeleted),
          ),
        );
      }
    }
    await update(tasks).write(
      const TasksCompanion(
        syncId: Value(null),
        localRevision: Value(1),
        pendingSync: Value(true),
      ),
    );
    await (update(workspaceFiles)..where(
          (row) => row.syncDisposition.isNotIn(['localOnly', 'repairRequired']),
        ))
        .write(
          const WorkspaceFilesCompanion(
            syncId: Value(null),
            localRevision: Value(1),
            pendingSync: Value(true),
            syncDisposition: Value('eligible'),
          ),
        );
    await (update(
      workspaceFiles,
    )..where((row) => row.syncDisposition.equals('repairRequired'))).write(
      const WorkspaceFilesCompanion(
        syncId: Value(null),
        localRevision: Value(1),
        pendingSync: Value(true),
      ),
    );
    await (update(
      workspaceFiles,
    )..where((row) => row.syncDisposition.equals('localOnly'))).write(
      const WorkspaceFilesCompanion(
        syncId: Value(null),
        localRevision: Value(0),
        pendingSync: Value(false),
      ),
    );
  }

  Future<int> enqueueRuntimeV2InitialSync() async {
    var changed = 0;
    for (final table in [
      'projects',
      'agent_skills',
      'agent_skill_files',
      'tasks',
    ]) {
      changed += await customUpdate(
        'UPDATE $table SET pending_sync = 1, local_revision = 1 '
        'WHERE is_deleted = 0 AND sync_id IS NULL AND pending_sync = 0',
        updates: {projects, agentSkills, agentSkillFiles, tasks},
      );
    }
    changed += await customUpdate(
      "UPDATE workspace_files SET pending_sync = 1, local_revision = 1, sync_disposition = 'eligible' "
      "WHERE is_deleted = 0 AND sync_id IS NULL AND pending_sync = 0 AND sync_disposition NOT IN ('localOnly','repairRequired')",
      updates: {workspaceFiles},
    );
    return changed;
  }
}
