// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';

/// Real upgrade-path test for migration v38 (P113): `system_prompts` gains
/// the nullable `default_model_key` persona-model column.
void main() {
  late Directory tempDir;
  late File dbFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('v38_upgrade_test');
    dbFile = File('${tempDir.path}/upgrade.sqlite');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  Future<List<String>> systemPromptColumns(AppDatabase db) async {
    final rows = await db
        .customSelect("SELECT name FROM pragma_table_info('system_prompts')")
        .get();
    return rows.map((row) => row.read<String>('name')).toList();
  }

  test('v37 -> v38 adds default_model_key and preserves prompts', () async {
    var db = AppDatabase.forTesting(NativeDatabase(dbFile));
    final promptId = await db
        .into(db.systemPrompts)
        .insert(
          SystemPromptsCompanion.insert(
            name: 'Existing persona',
            content: 'You are helpful.',
          ),
        );

    // Rewind system_prompts to its v37 shape. default_model_key is a plain
    // nullable TEXT column with no constraints, so DROP COLUMN is safe on
    // the bundled SQLite.
    await db.customStatement(
      'ALTER TABLE system_prompts DROP COLUMN default_model_key',
    );
    await db.customStatement('PRAGMA user_version = 37');
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(dbFile));
    expect(await systemPromptColumns(db), contains('default_model_key'));
    final existing = await (db.select(
      db.systemPrompts,
    )..where((table) => table.id.equals(promptId))).getSingle();
    expect(existing.name, 'Existing persona');
    expect(existing.content, 'You are helpful.');
    expect(existing.defaultModelKey, isNull);

    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), db.schemaVersion);
    await db.close();
  });
}
