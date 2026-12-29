// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;
import 'package:unboundchat/core/database/schema_migration_errors.dart';
import 'package:unboundchat/core/database/database.dart';

const _manifestTables = [
  'private_file_leases',
  'private_file_references',
  'private_file_operations',
  'private_file_objects',
];

class _V52Fixture extends AppDatabase {
  _V52Fixture(File file) : super.forTesting(NativeDatabase(file));
  @override
  int get schemaVersion => 52;
  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await insertBuiltInPrompts();
      for (final table in _manifestTables) {
        await customStatement('DROP TABLE IF EXISTS $table');
      }
    },
  );
}

Future<Map<String, List<Map<String, Object?>>>> _legacyRows(
  AppDatabase db,
) async {
  final result = <String, List<Map<String, Object?>>>{};
  for (final table in [
    'system_prompts',
    'folders',
    'conversations',
    'messages',
    'attachments',
  ]) {
    result[table] =
        (await db.customSelect('SELECT * FROM $table ORDER BY id').get())
            // v58 intentionally relinks foldered chats to their new project
            // (runtime v2 Folders -> Projects); that is covered by its own
            // migration tests, so it is not a legacy-reference change here.
            .map(
              (row) => table == 'conversations'
                  ? (Map.of(row.data)..remove('project_id'))
                  : row.data,
            )
            .toList();
  }
  return result;
}

void main() {
  test(
    'v52 upgrade preserves legacy references and creates four empty tables',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'private-manifest-v52-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/fixture.sqlite');
      final fixture = _V52Fixture(file);
      for (final statement in File(
        'test/fixtures/private_file_manifest_v52_rows.sql',
      ).readAsStringSync().split(';').where((text) => text.trim().isNotEmpty)) {
        await fixture.customStatement(statement);
      }
      final before = await _legacyRows(fixture);
      // The fixture uses today's columns with a v52 version stamp. v71's
      // Hermes unread index intentionally classifies historical message bodies;
      // this visible legacy text changes only its derived visibility bit.
      before['messages']!.single['hermes_text_visible'] = 1;
      await fixture.close();
      var db = AppDatabase.forTesting(NativeDatabase(file));
      expect(await _legacyRows(db), before);
      expect(
        (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
          'user_version',
        ),
        AppDatabase.currentSchemaVersion,
      );
      for (final table in _manifestTables) {
        expect(await db.customSelect('SELECT * FROM $table').get(), isEmpty);
      }
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(db.close);
      expect(await _legacyRows(db), before);
    },
  );
  test(
    'interrupted v53 replay preserves already created manifest rows',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'private-manifest-replay-',
      );
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/fixture.sqlite');
      var db = AppDatabase.forTesting(NativeDatabase(file));
      await db.customStatement(
        "INSERT INTO private_file_objects (owner_namespace,object_id,revision,logical_length) VALUES ('guest','retained',7,123)",
      );
      await db.customStatement('PRAGMA user_version = 52');
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(db.close);
      final row = await db
          .customSelect('SELECT * FROM private_file_objects')
          .getSingle();
      expect(row.read<String>('object_id'), 'retained');
      expect(row.read<int>('revision'), 7);
      expect(row.read<int>('logical_length'), 123);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    },
  );

  test('incomplete manifest schema rolls back without stamping v53', () async {
    final root = await Directory.systemTemp.createTemp(
      'private-manifest-broken-',
    );
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/fixture.sqlite');
    final fixture = _V52Fixture(file);
    await fixture.customStatement(
      'CREATE TABLE private_file_objects (object_id TEXT)',
    );
    await fixture.customStatement(
      "INSERT INTO private_file_objects(object_id) VALUES ('kept-original')",
    );
    await fixture.close();
    sqlite3.Database? originalNative;
    final db = AppDatabase.forTesting(
      NativeDatabase(
        file,
        setup: (native) {
          originalNative = native;
          native.execute('PRAGMA foreign_keys = ON');
        },
      ),
    );
    try {
      await expectLater(
        db.customSelect('SELECT 1').get(),
        throwsA(
          isA<SchemaMigrationIncompleteException>()
              .having((e) => e.fromVersion, 'original version', 52)
              .having(
                (e) => e.toVersion,
                'target version',
                AppDatabase.currentSchemaVersion,
              )
              .having(
                (e) => e.tableName,
                'original incomplete parent',
                'private_file_objects',
              )
              .having(
                (e) => e.missingColumns,
                'precise missing column',
                contains('owner_namespace'),
              ),
        ),
      );
      expect(
        originalNative!.select('PRAGMA foreign_keys').single['foreign_keys'],
        1,
      );
    } finally {
      await db.close();
    }
    final raw = sqlite3.sqlite3.open(file.path);
    try {
      expect(raw.select('PRAGMA user_version').single['user_version'], 52);
      expect(
        raw
            .select('SELECT * FROM private_file_objects')
            .map((row) => Map<String, Object?>.from(row))
            .toList(),
        [
          {'object_id': 'kept-original'},
        ],
      );
      expect(
        raw.select(
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'private_file_leases'",
        ),
        isEmpty,
      );
    } finally {
      raw.close();
    }
  });
}
