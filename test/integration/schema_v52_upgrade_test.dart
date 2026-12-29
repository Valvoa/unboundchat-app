// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/built_in_prompts.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v52.dart';
import 'package:unboundchat/core/database/system_prompt_sync_identity.dart';

const _v4 =
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$';

const _columns = {
  'sync_id': 'TEXT',
  'local_revision': 'INTEGER NOT NULL DEFAULT 0',
  'pending_sync': 'INTEGER NOT NULL DEFAULT 0',
  'is_deleted': 'INTEGER NOT NULL DEFAULT 0',
};

// Build a historical fixture without today's onCreate indexes. This works with
// both pre-regeneration and regenerated Drift code; fresh installs are tested
// separately through the unmodified production onCreate.
class _UpgradeFixtureDatabase extends AppDatabase {
  _UpgradeFixtureDatabase(File file, {this.version = 52})
    : super.forTesting(NativeDatabase(file));

  final int version;

  @override
  int get schemaVersion => version;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await insertBuiltInPrompts();
      for (final column in _columns.entries) {
        if (!await columnExists('system_prompts', column.key)) {
          await customStatement(
            'ALTER TABLE system_prompts ADD COLUMN '
            '${column.key} ${column.value}',
          );
        }
      }
    },
  );
}

Future<File> _createV51Fixture({bool duplicateKey = false}) async {
  final root = await Directory('build').createTemp('personas-v52-');
  addTearDown(() => root.delete(recursive: true));
  final file = File('${root.path}/upgrade.sqlite');
  final db = _UpgradeFixtureDatabase(file);
  try {
    await db.customStatement(
      'INSERT INTO system_prompts (name, content) VALUES (?, ?)',
      ['My persona', 'Keep this custom content'],
    );
    await db.customStatement(
      'INSERT INTO system_prompts (name, content, is_built_in) VALUES (?, ?, 1)',
      ['Ancient built-in', 'No key on this legacy row'],
    );
    if (duplicateKey) {
      await db.customStatement(
        'INSERT INTO system_prompts (name, content, is_built_in, built_in_key) '
        "VALUES ('Coder copy', 'Duplicate legacy persona', 1, 'coder')",
      );
    }
    for (final column in _columns.keys) {
      await db.customStatement(
        'ALTER TABLE system_prompts DROP COLUMN $column',
      );
    }
    await db.customStatement('PRAGMA user_version = 51');
  } finally {
    await db.close();
  }
  return file;
}

Future<List<Map<String, Object?>>> _snapshot(AppDatabase db) async =>
    (await db.customSelect('SELECT * FROM system_prompts ORDER BY id').get())
        .map((row) => row.data)
        .toList();

void main() {
  test('v51 duplicate built-in keys upgrade and reopen cleanly', () async {
    final file = await _createV51Fixture(duplicateKey: true);
    var db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(() => db.close());
    final before = await _snapshot(db);
    final ids = before.map((row) => row['sync_id']).toList();
    expect(ids, everyElement(isA<String>()));
    expect(ids.toSet(), hasLength(before.length));
    final coders = before
        .where((row) => row['built_in_key'] == 'coder')
        .toList();
    expect(coders, hasLength(2));
    expect(coders.first['sync_id'], builtInSystemPromptSyncId('coder'));
    expect(coders.first['pending_sync'], 0);
    expect(coders.last['sync_id'], matches(_v4));
    expect(coders.last['pending_sync'], 1);
    for (final row in before.where((row) => row['built_in_key'] == null)) {
      expect(row['sync_id'], matches(_v4));
    }
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      AppDatabase.currentSchemaVersion,
    );
    await db.close();
    db = AppDatabase.forTesting(NativeDatabase(file));
    expect(await _snapshot(db), before);
  });

  for (final empty in [true, false]) {
    test(
      'v51 upgrade handles ${empty ? "empty table" : "unknown and empty keys"}',
      () async {
        final file = await _createV51Fixture();
        final fixture = _UpgradeFixtureDatabase(file, version: 51);
        await fixture.customStatement('DELETE FROM system_prompts');
        if (!empty) {
          await fixture.customStatement(
            'INSERT INTO system_prompts (name, content, built_in_key) VALUES '
            "('Unknown', 'A', 'retired-key'), ('Unknown copy', 'B', 'retired-key'), "
            "('Empty', 'C', '')",
          );
        }
        await fixture.close();
        final db = AppDatabase.forTesting(NativeDatabase(file));
        addTearDown(db.close);
        final rows = await _snapshot(db);
        expect(rows, hasLength(empty ? 0 : 3));
        if (!empty) {
          expect(rows[0]['sync_id'], builtInSystemPromptSyncId('retired-key'));
          expect(rows[1]['sync_id'], matches(_v4));
          expect(rows[2]['sync_id'], matches(_v4));
        }
        await migrateToV52(db.createMigrator(), db);
        expect(await _snapshot(db), rows);
      },
    );
  }

  for (final indexed in [false, true]) {
    test('v52 replay repairs pre-set IDs with unique index = $indexed', () async {
      final file = await _createV51Fixture(duplicateKey: true);
      final fixture = _UpgradeFixtureDatabase(file, version: 51);
      for (final column in _columns.entries) {
        await fixture.customStatement(
          'ALTER TABLE system_prompts ADD COLUMN ${column.key} ${column.value}',
        );
      }
      final coderId = builtInSystemPromptSyncId('coder');
      await fixture.customStatement(
        "UPDATE system_prompts SET sync_id = ? WHERE name = 'My persona'",
        [coderId],
      );
      await fixture.customStatement(
        "UPDATE system_prompts SET sync_id = ? WHERE built_in_key = 'coder' "
        'AND id = (SELECT MIN(id) FROM system_prompts WHERE built_in_key = ?)',
        [builtInSystemPromptSyncId('assistant'), 'coder'],
      );
      const retained = 'ea1313de-d040-4a82-8593-73752d601e16';
      await fixture.customStatement(
        "UPDATE system_prompts SET sync_id = ? WHERE name = 'Ancient built-in'",
        [retained],
      );
      if (indexed) {
        await fixture.customStatement(
          'CREATE UNIQUE INDEX system_prompts_sync_id_unique '
          'ON system_prompts(sync_id) WHERE sync_id IS NOT NULL',
        );
      } else {
        await fixture.customStatement(
          "UPDATE system_prompts SET sync_id = ? WHERE name = 'Coder copy'",
          [coderId],
        );
      }
      await fixture.close();
      var db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(() => db.close());
      final rows = await _snapshot(db);
      expect(rows.map((row) => row['sync_id']).toSet(), hasLength(rows.length));
      expect(rows.map((row) => row['sync_id']), everyElement(isA<String>()));
      expect(
        rows.firstWhere((row) => row['name'] == 'Ancient built-in')['sync_id'],
        retained,
      );
      final coders = rows
          .where((row) => row['built_in_key'] == 'coder')
          .toList();
      expect(coders.first['sync_id'], coderId);
      expect(coders.last['sync_id'], matches(_v4));
      await migrateToV52(db.createMigrator(), db);
      expect(await _snapshot(db), rows);
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(file));
      expect(await _snapshot(db), rows);
    });
  }

  test('v52 upgrade preserves personas and assigns sync identities', () async {
    final file = await _createV51Fixture();
    final db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(db.close);

    final columns = await db
        .customSelect('PRAGMA table_info(system_prompts)')
        .get();
    expect(
      columns.map((row) => row.read<String>('name')),
      containsAll(_columns.keys),
    );
    final custom = await db
        .customSelect("SELECT * FROM system_prompts WHERE name = 'My persona'")
        .getSingle();
    expect(custom.read<String>('content'), 'Keep this custom content');
    expect(custom.read<String>('sync_id'), hasLength(36));
    expect(custom.read<int>('pending_sync'), 1);

    final builtIns = await db
        .customSelect(
          'SELECT * FROM system_prompts WHERE built_in_key IS NOT NULL',
        )
        .get();
    expect(builtIns, hasLength(builtInPromptDefinitions.length));
    for (final row in builtIns) {
      expect(
        row.read<String>('sync_id'),
        builtInSystemPromptSyncId(row.read<String>('built_in_key')),
      );
      expect(row.read<int>('pending_sync'), 0);
    }
    final ancient = await db
        .customSelect(
          "SELECT * FROM system_prompts WHERE name = 'Ancient built-in'",
        )
        .getSingle();
    expect(ancient.read<String>('sync_id'), hasLength(36));
    expect(ancient.read<int>('pending_sync'), 1);
    for (final row in await _snapshot(db)) {
      expect(row['local_revision'], 0);
      expect(row['is_deleted'], 0);
    }
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      AppDatabase.currentSchemaVersion,
    );
    expect(
      await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'index' "
            "AND name = 'system_prompts_sync_id_unique'",
          )
          .get(),
      hasLength(1),
    );
    await expectLater(
      db.customStatement(
        'INSERT INTO system_prompts (name, content, sync_id) VALUES (?, ?, ?)',
        ['Duplicate', 'Rejected', custom.read<String>('sync_id')],
      ),
      throwsA(
        isA<SqliteException>().having(
          (error) => error.extendedResultCode,
          'unique constraint',
          2067,
        ),
      ),
    );
    await db.customStatement(
      'INSERT INTO system_prompts (name, content, sync_id) '
      "VALUES ('Null one', 'Allowed', NULL), ('Null two', 'Allowed', NULL)",
    );
    expect(
      await db
          .customSelect('SELECT id FROM system_prompts WHERE sync_id IS NULL')
          .get(),
      hasLength(2),
    );
  });

  test(
    'v52 upgrade replay and reopen preserve every row and identity',
    () async {
      final file = await _createV51Fixture();
      var db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(() => db.close());
      final before = await _snapshot(db);

      // Re-enter the ladder with all four columns already present.
      await db.customStatement('PRAGMA user_version = 51');
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(file));
      expect(await _snapshot(db), before);
      await migrateToV52(db.createMigrator(), db);
      expect(await _snapshot(db), before);
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(file));
      expect(await _snapshot(db), before);
    },
  );

  test(
    'fresh v52 database has persona sync columns and built-in IDs',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final columns = await db
          .customSelect('PRAGMA table_info(system_prompts)')
          .get();
      expect(
        columns.map((row) => row.read<String>('name')),
        containsAll(_columns.keys),
      );
      final rows = await db.customSelect('SELECT * FROM system_prompts').get();
      expect(rows, hasLength(builtInPromptDefinitions.length));
      for (final row in rows) {
        expect(
          row.read<String>('sync_id'),
          builtInSystemPromptSyncId(row.read<String>('built_in_key')),
        );
        expect(row.read<int>('pending_sync'), 0);
      }
    },
  );
}
