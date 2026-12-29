// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Add the runtime v2 records without moving any existing user data.
Future<void> migrateToV57(Migrator m, AppDatabase db) async {
  for (final table in <TableInfo<Table, Object?>>[
    db.agentSessions,
    db.agentSessionMessages,
    db.agentSkills,
    db.agentSkillFiles,
    db.agentSkillVersions,
    db.agentLearningJobs,
    db.tasks,
    db.workspaceFiles,
    db.workspaceFileRevisions,
    db.agentScheduleJobs,
    db.agentScheduleOccurrences,
    db.appDataMigrations,
  ]) {
    if (!await db.tableExists(table.actualTableName)) {
      await m.createTable(table);
    }
  }
  // Very old databases (e.g. a v29 fixture) may reach v57 without these
  // tables; their later onCreate/beforeOpen repair creates them with the
  // columns already present, so only alter tables that exist.
  if (await db.tableExists('projects') &&
      !await db.columnExists('projects', 'legacy_folder_id')) {
    await m.addColumn(db.projects, db.projects.legacyFolderId);
  }
  if (await db.tableExists('system_prompts') &&
      !await db.columnExists('system_prompts', 'hidden_at')) {
    await m.addColumn(db.systemPrompts, db.systemPrompts.hiddenAt);
  }
  await db.createAgentRuntimeV2Indexes();
}
