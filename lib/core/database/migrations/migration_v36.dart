// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 35 to 36: learned skill recipes gain outcome
/// counters and a promotion lifecycle. Existing recipes predate automatic
/// evaluation, so the column default deliberately backfills them as `active`
/// with zero outcomes; newly drafted learned skills explicitly start `trial`.
Future<void> migrateToV36(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('agent_skill_recipes')) return;

  if (!await db.columnExists('agent_skill_recipes', 'success_count')) {
    await m.addColumn(db.agentSkillRecipes, db.agentSkillRecipes.successCount);
  }
  if (!await db.columnExists('agent_skill_recipes', 'failure_count')) {
    await m.addColumn(db.agentSkillRecipes, db.agentSkillRecipes.failureCount);
  }
  if (!await db.columnExists('agent_skill_recipes', 'last_outcome_at')) {
    await m.addColumn(db.agentSkillRecipes, db.agentSkillRecipes.lastOutcomeAt);
  }
  if (!await db.columnExists('agent_skill_recipes', 'promotion_state')) {
    await m.addColumn(
      db.agentSkillRecipes,
      db.agentSkillRecipes.promotionState,
    );
  }
}
