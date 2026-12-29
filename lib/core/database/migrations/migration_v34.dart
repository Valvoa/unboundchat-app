// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

Future<void> migrateToV34(Migrator m, AppDatabase db) async {
  // Migration from version 33 to 34: agent skill recipes gain a
  // provenance marker so the agent can auto-save "learned" skills that
  // are visually distinct from user/built-in recipes and separately
  // toggleable. Existing rows backfill to origin='user' (correct: every
  // pre-existing non-built-in recipe was user-authored; built-ins stay
  // identified by the is_built_in column).
  if (await db.tableExists('agent_skill_recipes')) {
    if (!await db.columnExists('agent_skill_recipes', 'origin')) {
      await m.addColumn(db.agentSkillRecipes, db.agentSkillRecipes.origin);
    }
    if (!await db.columnExists('agent_skill_recipes', 'learned_disabled')) {
      await m.addColumn(
        db.agentSkillRecipes,
        db.agentSkillRecipes.learnedDisabled,
      );
    }
  }
}
