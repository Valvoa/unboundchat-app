// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/services/agent/runtime/skills/recipes_migration.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  test('migrates user and learned recipes once and leaves built-ins out', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement(
      "INSERT INTO agent_skill_recipes (name, description, body_markdown, origin) "
      "VALUES ('My Recipe', 'User note', 'User body', 'user')",
    );
    await db.customStatement(
      "INSERT INTO agent_skill_recipes (name, description, body_markdown, origin) "
      "VALUES ('Learned Recipe', 'Learned note', 'Learned body', 'learned')",
    );
    await db.customStatement(
      "INSERT INTO agent_skill_recipes (name, body_markdown, origin, is_built_in) "
      "VALUES ('Built-in', 'Built body', 'builtin', 1)",
    );
    final repository = DriftSkillRepository(db);
    final migration = RecipesToSkillsMigration(db, repository);
    expect(await migration.run(), 2);
    expect(await migration.run(), 0);
    final all = await repository.all(includeArchived: true);
    expect(all.length, 2);
    expect(
      all.singleWhere((s) => s.body == 'User body').provenance,
      SkillProvenance.user,
    );
    final learned = all.singleWhere((s) => s.body == 'Learned body');
    expect(learned.provenance, SkillProvenance.agent);
    expect(learned.state, SkillState.archived);
    final rows = await db.select(db.agentSkills).get();
    expect(rows.every((row) => row.legacyRecipeId != null), isTrue);
  });
}
