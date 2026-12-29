// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

import '../helpers/production_v34_database_fixture.dart';

/// Real upgrade-path test for migration v35 (P81).
///
/// Builds a database file, rewinds system_prompts to the real v34 shape
/// (removing every later column, re-adding the four deprecated skill columns,
/// setting user_version = 34, and flipping the default prompt's folded flags
/// on), then reopens it so Drift runs the complete current migration ladder.
void main() {
  late Directory tempDir;
  late File dbFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('v35_upgrade_test');
    dbFile = File('${tempDir.path}/upgrade.sqlite');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  Future<List<String>> systemPromptColumns(AppDatabase db) async {
    final rows = await db
        .customSelect("SELECT name FROM pragma_table_info('system_prompts')")
        .get();
    return rows.map((r) => r.read<String>('name')).toList();
  }

  test(
    'v34 -> current preserves rows and applies v35/v40 transforms',
    () async {
      // 1. Create a fresh database file, then rewind system_prompts to the
      // exact production v34 column set. In particular, default_model_key does
      // not exist until v38.
      var db = AppDatabase.forTesting(NativeDatabase(dbFile));
      await db.customStatement('DELETE FROM legacy_migration_stash');
      await db
          .into(db.systemPrompts)
          .insert(
            SystemPromptsCompanion.insert(
              name: 'My Default',
              content: 'Custom default prompt',
              isDefault: const Value(true),
            ),
          );
      await db
          .into(db.agentMemories)
          .insert(
            AgentMemoriesCompanion.insert(
              memoryUuid: 'agent.profile.global',
              type: AgentMemoryType.profile,
              title: 'Legacy inferred profile',
              summary: 'Must be quarantined by migration v40',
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
              summary: 'Must remain enabled',
              scope: AgentMemoryScope.global,
              includeInHydration: const Value(true),
            ),
          );
      await rewindToProductionV34(
        db,
        toolsEnabled: true,
        taskManagerEnabled: true,
      );
      await db.close();

      // 2. Reopen: Drift sees user_version 34 and runs the entire ladder.
      db = AppDatabase.forTesting(NativeDatabase(dbFile));
      final columns = await systemPromptColumns(db);
      for (final column in productionV34DeprecatedSystemPromptColumns) {
        expect(columns, isNot(contains(column)));
      }
      expect(columns, contains('default_model_key'));

      final stash = {
        for (final row in await db.select(db.legacyMigrationStash).get())
          row.stashKey: row.stashValue,
      };
      expect(stash['system_prompts.tools_enabled'], '1');
      expect(stash['system_prompts.task_manager_enabled'], '1');

      // onCreate seeds built-in prompts; all rows must survive the rebuild.
      final prompts = await db.select(db.systemPrompts).get();
      expect(prompts.length, greaterThan(1), reason: 'built-ins preserved');
      final mine = prompts.where((p) => p.isDefault).single;
      expect(mine.name, 'My Default');
      expect(mine.content, 'Custom default prompt');

      final profile =
          await (db.select(db.agentMemories)
                ..where((row) => row.memoryUuid.equals('agent.profile.global')))
              .getSingle();
      final ordinary = await (db.select(
        db.agentMemories,
      )..where((row) => row.id.equals(ordinaryMemoryId))).getSingle();
      expect(profile.includeInHydration, isFalse);
      expect(profile.updatedBy, 'migration');
      expect(ordinary.includeInHydration, isTrue);
      expect(ordinary.updatedBy, 'user');

      final version = await db.customSelect('PRAGMA user_version').getSingle();
      // The ladder continues past v35 as new migrations land; assert the
      // upgrade reached the CURRENT schema version.
      expect(version.read<int>('user_version'), db.schemaVersion);
      await db.close();
    },
  );
}
