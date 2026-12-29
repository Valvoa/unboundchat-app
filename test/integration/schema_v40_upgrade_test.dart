// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_memory.dart';

/// Real upgrade-path test for migration v40 (P140): durable model inference is
/// disabled until the user reviews and explicitly enables it.
void main() {
  late Directory tempDir;
  late File dbFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('v40_upgrade_test');
    dbFile = File('${tempDir.path}/upgrade.sqlite');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  test('v39 -> v40 quarantines legacy inferred durable content', () async {
    var db = AppDatabase.forTesting(NativeDatabase(dbFile));
    await db
        .into(db.agentMemories)
        .insert(
          AgentMemoriesCompanion.insert(
            memoryUuid: agentUserProfileMemoryUuid,
            type: AgentMemoryType.profile,
            title: 'User profile',
            summary: 'Legacy inferred profile',
            scope: AgentMemoryScope.global,
            sourceKind: const Value(AgentMemorySourceKind.agentRun),
            includeInHydration: const Value(true),
          ),
        );
    await db
        .into(db.agentMemories)
        .insert(
          AgentMemoriesCompanion.insert(
            memoryUuid: agentUserDigestMemoryUuid,
            type: AgentMemoryType.profile,
            title: 'User memory digest',
            summary: 'Legacy inferred digest',
            scope: AgentMemoryScope.global,
            sourceKind: const Value(AgentMemorySourceKind.agentRun),
            includeInHydration: const Value(true),
          ),
        );
    final ordinaryMemoryId = await db
        .into(db.agentMemories)
        .insert(
          AgentMemoriesCompanion.insert(
            memoryUuid: 'user.approved.preference',
            type: AgentMemoryType.preference,
            title: 'Approved preference',
            summary: 'Keep this memory enabled',
            scope: AgentMemoryScope.global,
            includeInHydration: const Value(true),
          ),
        );
    final learnedId = await db
        .into(db.agentSkillRecipes)
        .insert(
          AgentSkillRecipesCompanion.insert(
            name: 'Legacy learned skill',
            bodyMarkdown: 'Run inferred steps.',
            origin: const Value('learned'),
            learnedDisabled: const Value(false),
          ),
        );
    final userRecipeId = await db
        .into(db.agentSkillRecipes)
        .insert(
          AgentSkillRecipesCompanion.insert(
            name: 'User recipe',
            bodyMarkdown: 'Run user-authored steps.',
            origin: const Value('user'),
            learnedDisabled: const Value(false),
          ),
        );

    await db.customStatement('PRAGMA user_version = 39');
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(dbFile));
    final profile =
        await (db.select(db.agentMemories)..where(
              (table) => table.memoryUuid.equals(agentUserProfileMemoryUuid),
            ))
            .getSingle();
    final digest =
        await (db.select(db.agentMemories)..where(
              (table) => table.memoryUuid.equals(agentUserDigestMemoryUuid),
            ))
            .getSingle();
    final ordinary = await (db.select(
      db.agentMemories,
    )..where((table) => table.id.equals(ordinaryMemoryId))).getSingle();
    final learned = await (db.select(
      db.agentSkillRecipes,
    )..where((table) => table.id.equals(learnedId))).getSingle();
    final userRecipe = await (db.select(
      db.agentSkillRecipes,
    )..where((table) => table.id.equals(userRecipeId))).getSingle();

    expect(profile.includeInHydration, isFalse);
    expect(profile.updatedBy, 'migration');
    expect(digest.includeInHydration, isFalse);
    expect(digest.updatedBy, 'migration');
    expect(ordinary.includeInHydration, isTrue);
    expect(learned.learnedDisabled, isTrue);
    expect(learned.localRevision, 1);
    expect(learned.pendingSync, isTrue);
    expect(userRecipe.learnedDisabled, isFalse);

    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), db.schemaVersion);
    await db.close();
  });
}
