// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import 'database.dart';

/// Frozen identities: manifest versions change content, never stock identity.
const _stockNamespace = '50e0a1a9-8cb2-42a6-a908-75b0c85b1f77';

String bundledSkillSyncId(String key) =>
    const Uuid().v5(_stockNamespace, 'skill:$key');

String bundledSkillFileSyncId(String headSyncId, String path) =>
    const Uuid().v5(_stockNamespace, 'skill-file:$headSyncId:$path');

/// Re-identifies a historical random stock graph without forgetting its old
/// cloud references. Each alias keeps its independent acknowledged revision;
/// incoming support rows can still find the parent after reload or adoption.
Future<void> normalizeBundledSkillIdentity(
  AppDatabase db,
  int skillId, {
  String? verifiedHistoricalKey,
}) => db.transaction(() async {
  final head = await (db.select(
    db.agentSkills,
  )..where((row) => row.id.equals(skillId))).getSingleOrNull();
  final key = head?.bundledKey ?? verifiedHistoricalKey;
  if (head == null || key == null) return;
  final canonical = bundledSkillSyncId(key);
  if (head.syncId == canonical) return;
  if (head.syncId case final previous?) {
    await db
        .into(db.runtimeV2SyncAliases)
        .insertOnConflictUpdate(
          RuntimeV2SyncAliasesCompanion.insert(
            entityType: 'agent_skill',
            remoteSyncId: previous,
            localEntityId: head.id,
            remoteRevision: Value(
              head.pendingSync && head.localRevision > 0
                  ? head.localRevision - 1
                  : head.localRevision,
            ),
            stableKey: Value(key),
          ),
        );
  }
  await (db.update(
    db.agentSkills,
  )..where((row) => row.id.equals(head.id))).write(
    AgentSkillsCompanion(
      syncId: Value(canonical),
      localRevision: const Value(1),
      pendingSync: const Value(true),
    ),
  );
  for (final file in await (db.select(
    db.agentSkillFiles,
  )..where((row) => row.skillId.equals(head.id))).get()) {
    if (file.syncId case final previous?) {
      await db
          .into(db.runtimeV2SyncAliases)
          .insertOnConflictUpdate(
            RuntimeV2SyncAliasesCompanion.insert(
              entityType: 'agent_skill_file',
              remoteSyncId: previous,
              localEntityId: file.id,
              remoteRevision: Value(
                file.pendingSync && file.localRevision > 0
                    ? file.localRevision - 1
                    : file.localRevision,
              ),
              stableKey: Value('$key/${file.path}'),
            ),
          );
    }
    await (db.update(
      db.agentSkillFiles,
    )..where((row) => row.id.equals(file.id))).write(
      AgentSkillFilesCompanion(
        syncId: Value(bundledSkillFileSyncId(canonical, file.path)),
        localRevision: const Value(1),
        pendingSync: const Value(true),
      ),
    );
  }
});
