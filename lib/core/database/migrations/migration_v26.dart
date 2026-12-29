// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

Future<void> migrateToV26(Migrator m, AppDatabase db) async {
  // Migration from version 25 to 26: Add mobile-first agent runtime
  // tables. V1 keeps runs local-only, but sync identity columns are
  // present so future encrypted sync can adopt stable IDs.
  if (!await db.tableExists('agent_runs')) {
    await m.createTable(db.agentRuns);
  }
  if (!await db.tableExists('agent_run_steps')) {
    await m.createTable(db.agentRunSteps);
  }
  if (!await db.tableExists('agent_workspace_files')) {
    await m.createTable(db.agentWorkspaceFiles);
  }
  if (!await db.tableExists('agent_run_sources')) {
    await m.createTable(db.agentRunSources);
  }
  if (!await db.tableExists('agent_skill_recipes')) {
    await m.createTable(db.agentSkillRecipes);
  }
  await db.createAgentRuntimeIndexes();
}
