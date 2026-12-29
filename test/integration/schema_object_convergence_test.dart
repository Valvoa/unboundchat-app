// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database.dart';

final class _SchemaObject {
  const _SchemaObject({
    required this.type,
    required this.name,
    required this.tableName,
    required this.sql,
  });

  final String type;
  final String name;
  final String tableName;
  final String sql;

  String get key => '$type:$name';

  String get signature => jsonEncode({
    'name': name,
    'sql': sql,
    'tbl_name': tableName,
    'type': type,
  });
}

String _normalizeSchemaSql(String sql) {
  return sql
      .replaceAllMapped(
        RegExp(r'"([a-zA-Z_][a-zA-Z0-9_$]*)"'),
        (match) => match.group(1)!,
      )
      .toLowerCase()
      .replaceAll(RegExp(r'\bif\s+not\s+exists\b'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll(RegExp(r'\s*;\s*$'), '')
      .trim();
}

Future<String> _readSchemaDumpFromDatabase(AppDatabase database) async {
  final rows = await database.customSelect('''
      SELECT type, name, tbl_name, sql
      FROM sqlite_schema
      ORDER BY type, name
    ''').get();
  return jsonEncode([for (final row in rows) row.data]);
}

Future<String> _readSchemaDump(File file) async {
  final database = AppDatabase.forTesting(
    NativeDatabase(file, enableMigrations: false),
  );
  try {
    return await _readSchemaDumpFromDatabase(database);
  } finally {
    await database.close();
  }
}

Future<List<_SchemaObject>> _readComparedSchemaObjects(File file) async {
  final database = AppDatabase.forTesting(
    NativeDatabase(file, enableMigrations: false),
  );
  try {
    final rows = await database.customSelect('''
      SELECT type, name, tbl_name, sql
      FROM sqlite_schema
      WHERE sql IS NOT NULL
        AND (type IN ('index', 'trigger', 'view') OR name = 'messages_fts')
      ORDER BY type, name
    ''').get();
    return [
      for (final row in rows)
        _SchemaObject(
          type: row.read<String>('type'),
          name: row.read<String>('name'),
          tableName: row.read<String>('tbl_name'),
          sql: _normalizeSchemaSql(row.read<String>('sql')),
        ),
    ];
  } finally {
    await database.close();
  }
}

Future<List<_SchemaObject>> _readRawCustomIndexes(File file) async {
  final database = sqlite.sqlite3.open(
    file.path,
    mode: sqlite.OpenMode.readOnly,
  );
  try {
    final customIndexNames = AppDatabase.customIndexNamesForTesting.toSet();
    final rows = database.select('''
      SELECT type, name, tbl_name, sql
      FROM sqlite_schema
      WHERE type = 'index' AND sql IS NOT NULL
      ORDER BY type, name
    ''');
    return [
      for (final row in rows)
        if (customIndexNames.contains(row['name'] as String))
          _SchemaObject(
            type: row['type'] as String,
            name: row['name'] as String,
            tableName: row['tbl_name'] as String,
            sql: row['sql'] as String,
          ),
    ];
  } finally {
    database.close();
  }
}

List<String> _schemaObjectDiff(
  List<_SchemaObject> pristine,
  List<_SchemaObject> migrated,
) {
  final pristineByKey = {for (final object in pristine) object.key: object};
  final migratedByKey = {for (final object in migrated) object.key: object};
  final keys = {...pristineByKey.keys, ...migratedByKey.keys}.toList()..sort();
  return [
    for (final key in keys)
      if (!migratedByKey.containsKey(key))
        'MISSING ${pristineByKey[key]!.signature}'
      else if (!pristineByKey.containsKey(key))
        'LEFTOVER ${migratedByKey[key]!.signature}'
      else if (pristineByKey[key]!.signature != migratedByKey[key]!.signature)
        'TEXTUAL_DDL_DRIFT $key\n'
            '  PRISTINE ${pristineByKey[key]!.signature}\n'
            '  MIGRATED ${migratedByKey[key]!.signature}',
  ];
}

Future<void> _createPristineDatabase(File file) async {
  final database = AppDatabase.forTesting(NativeDatabase(file));
  await database.customSelect('SELECT 1').getSingle();
  await database.close();
}

Future<void> _editSchema(
  File file,
  Future<void> Function(AppDatabase database) edit,
) async {
  final database = AppDatabase.forTesting(
    NativeDatabase(file, enableMigrations: false),
  );
  try {
    await edit(database);
  } finally {
    await database.close();
  }
}

Future<void> _reconvergeCustomIndexes(File file) => _editSchema(
  file,
  (database) => database.reconvergeCustomIndexesForTesting(),
);

void _printSchemaObjectDiff(String label, List<String> differences) {
  // Kept intentionally visible for field-equivalent failure evidence.
  // ignore: avoid_print
  print('$label\n${differences.join('\n')}');
}

Future<void> _createMigratedSchemaV1Database(
  File file, {
  bool useHistoricalIndexSpelling = false,
}) async {
  var database = AppDatabase.forTesting(
    NativeDatabase(file, enableMigrations: false),
  );
  await database.customStatement('''
    CREATE TABLE conversations (
      id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
      title TEXT NOT NULL,
      created_at INTEGER NOT NULL DEFAULT
        (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)),
      updated_at INTEGER NOT NULL DEFAULT
        (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)),
      is_bookmarked INTEGER NOT NULL DEFAULT 0
        CHECK (is_bookmarked IN (0, 1)),
      model_id TEXT,
      provider_id TEXT
    )
  ''');
  await database.customStatement('''
    CREATE TABLE messages (
      id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
      conversation_id INTEGER NOT NULL REFERENCES conversations(id),
      content TEXT NOT NULL,
      role TEXT NOT NULL,
      status TEXT NOT NULL,
      created_at INTEGER NOT NULL DEFAULT
        (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)),
      model_id TEXT,
      token_count INTEGER
    )
  ''');
  await database.customStatement('''
    CREATE TABLE attachments (
      id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
      message_id INTEGER NOT NULL REFERENCES messages(id),
      file_path TEXT NOT NULL,
      file_name TEXT NOT NULL,
      type TEXT NOT NULL,
      file_size INTEGER NOT NULL,
      mime_type TEXT,
      thumbnail_path TEXT
    )
  ''');
  await database.customStatement(
    "INSERT INTO conversations (id, title) "
    "VALUES (1, 'Preserved conversation')",
  );
  await database.customStatement(
    "INSERT INTO messages (id, conversation_id, content, role, status) "
    "VALUES (1, 1, 'Preserved message', 'user', 'sent')",
  );
  await database.customStatement(
    "INSERT INTO attachments "
    "(message_id, file_path, file_name, type, file_size) "
    "VALUES (1, 'preserved.txt', 'preserved.txt', 'document', 17)",
  );
  await database.customStatement('PRAGMA user_version = 1');
  await database.close();

  database = AppDatabase.forTesting(NativeDatabase(file));
  await database.customSelect('SELECT 1').getSingle();
  if (useHistoricalIndexSpelling) {
    // SQLite preserves the submitted spelling of semantically identical DDL.
    // Released databases can therefore retain quoted historical identifiers.
    await database.customStatement('DROP INDEX idx_messages_conversation');
    await database.customStatement('''
      CREATE INDEX "idx_messages_conversation"
      ON "messages" ("conversation_id", "created_at")
      WHERE "is_deleted" = 0
    ''');
  }
  await database.close();
}

void main() {
  late Directory tempDirectory;

  final syncStateDamageScenarios =
      <({String label, Future<void> Function(AppDatabase) damage})>[
        (
          label: 'missing',
          damage: (database) => database.customStatement(
            'DROP INDEX sync_state_entity_type_unique',
          ),
        ),
        (
          label: 'historical_ddl',
          damage: (database) async {
            await database.customStatement(
              'DROP INDEX sync_state_entity_type_unique',
            );
            await database.customStatement('''
              CREATE UNIQUE INDEX sync_state_entity_type_unique
              ON sync_state (entity_type)
            ''');
          },
        ),
      ];

  setUp(() async {
    tempDirectory = await Directory.systemTemp.createTemp(
      'schema-object-convergence-',
    );
  });

  tearDown(() async {
    if (await tempDirectory.exists()) {
      await tempDirectory.delete(recursive: true);
    }
  });

  for (final scenario in syncStateDamageScenarios) {
    test(
      'field sync-state index damage (${scenario.label}) reconverges',
      () async {
        final pristineFile = File(
          p.join(tempDirectory.path, 'pristine-${scenario.label}.sqlite'),
        );
        final migratedFile = File(
          p.join(tempDirectory.path, 'migrated-${scenario.label}.sqlite'),
        );
        await _createPristineDatabase(pristineFile);
        await _createMigratedSchemaV1Database(migratedFile);
        await _editSchema(migratedFile, scenario.damage);

        final pristineRaw = await _readRawCustomIndexes(pristineFile);
        final damagedDifferences = _schemaObjectDiff(
          pristineRaw,
          await _readRawCustomIndexes(migratedFile),
        );
        _printSchemaObjectDiff(
          'CUSTOM_INDEX_DAMAGE_BEFORE_${scenario.label.toUpperCase()}',
          damagedDifferences,
        );
        expect(
          damagedDifferences.join('\n'),
          contains('sync_state_entity_type_unique'),
        );

        await _reconvergeCustomIndexes(migratedFile);

        final exactDifferences = _schemaObjectDiff(
          pristineRaw,
          await _readRawCustomIndexes(migratedFile),
        );
        final installerDifferences = _schemaObjectDiff(
          await _readComparedSchemaObjects(pristineFile),
          await _readComparedSchemaObjects(migratedFile),
        );
        _printSchemaObjectDiff(
          'CUSTOM_INDEX_EXACT_DIFF_AFTER_${scenario.label.toUpperCase()}',
          exactDifferences,
        );
        _printSchemaObjectDiff(
          'INSTALLER_SCHEMA_OBJECT_DIFF_AFTER_${scenario.label.toUpperCase()}',
          installerDifferences,
        );

        expect(exactDifferences, isEmpty);
        expect(installerDifferences, isEmpty);
      },
    );
  }

  test('every custom index reconverges when missing', () async {
    final pristineFile = File(p.join(tempDirectory.path, 'pristine.sqlite'));
    final migratedFile = File(p.join(tempDirectory.path, 'migrated.sqlite'));
    await _createPristineDatabase(pristineFile);
    await _createMigratedSchemaV1Database(migratedFile);

    final names = AppDatabase.customIndexNamesForTesting;
    expect(names.toSet(), hasLength(names.length));
    final pristineRaw = await _readRawCustomIndexes(pristineFile);

    for (final name in names) {
      await _editSchema(
        migratedFile,
        (database) => database.customStatement('DROP INDEX $name'),
      );
      final damagedDifferences = _schemaObjectDiff(
        pristineRaw,
        await _readRawCustomIndexes(migratedFile),
      );
      expect(
        damagedDifferences.join('\n'),
        contains(name),
        reason: 'Dropping $name must produce a named schema-object mismatch',
      );

      await _reconvergeCustomIndexes(migratedFile);
      final repairedDifferences = _schemaObjectDiff(
        pristineRaw,
        await _readRawCustomIndexes(migratedFile),
      );
      expect(
        repairedDifferences,
        isEmpty,
        reason: '$name did not reconverge: ${repairedDifferences.join('\n')}',
      );
    }
  });

  test('custom index reconvergence is schema-dump idempotent', () async {
    final pristineFile = File(p.join(tempDirectory.path, 'pristine.sqlite'));
    await _createPristineDatabase(pristineFile);
    final schemaBefore = await _readSchemaDump(pristineFile);

    await _reconvergeCustomIndexes(pristineFile);

    expect(await _readSchemaDump(pristineFile), schemaBefore);
  });

  test('schema v1 migration converges to pristine schema objects', () async {
    final pristineFile = File(p.join(tempDirectory.path, 'pristine.sqlite'));
    final migratedFile = File(p.join(tempDirectory.path, 'migrated.sqlite'));
    await _createPristineDatabase(pristineFile);
    await _createMigratedSchemaV1Database(migratedFile);

    final differences = _schemaObjectDiff(
      await _readComparedSchemaObjects(pristineFile),
      await _readComparedSchemaObjects(migratedFile),
    );
    // Kept intentionally visible: a future mismatch must provide the complete
    // installer-equivalent object diff in local and CI output.
    // ignore: avoid_print
    print(
      'SCHEMA_OBJECT_DIFF_BEGIN\n${differences.join('\n')}\n'
      'SCHEMA_OBJECT_DIFF_END',
    );

    expect(differences, isEmpty);
  });

  test(
    'schema v1 migration with historical DDL passes installer validation',
    () async {
      final liveFile = File(p.join(tempDirectory.path, 'live.sqlite'));
      final migratedFile = File(p.join(tempDirectory.path, 'migrated.sqlite'));
      await _createPristineDatabase(liveFile);
      await _createMigratedSchemaV1Database(
        migratedFile,
        useHistoricalIndexSpelling: true,
      );
      final candidateBytesBefore = await migratedFile.readAsBytes();
      final candidateSchemaBefore = await _readSchemaDump(migratedFile);

      final liveDatabase = AppDatabase.forTesting(
        NativeDatabase(liveFile),
        databaseFileOverride: liveFile,
      );
      expect(await liveDatabase.closeAndReplace(migratedFile), isTrue);
      expect(await AppDatabase.finalizeInProcessInstalledRestores(), isTrue);
      expect(await migratedFile.readAsBytes(), candidateBytesBefore);
      expect(await _readSchemaDump(migratedFile), candidateSchemaBefore);

      var restored = AppDatabase.forTesting(
        NativeDatabase(liveFile),
        databaseFileOverride: liveFile,
      );
      expect(
        (await restored.select(restored.conversations).get()).single.title,
        'Preserved conversation',
      );
      expect(
        (await restored.select(restored.messages).get()).single.content,
        'Preserved message',
      );
      expect(
        (await restored.select(restored.attachments).get()).single.fileName,
        'preserved.txt',
      );
      final installedSchemaOnce = await _readSchemaDumpFromDatabase(restored);

      expect(await restored.closeAndReplace(migratedFile), isTrue);
      expect(await AppDatabase.finalizeInProcessInstalledRestores(), isTrue);
      expect(await migratedFile.readAsBytes(), candidateBytesBefore);

      restored = AppDatabase.forTesting(NativeDatabase(liveFile));
      expect(await _readSchemaDumpFromDatabase(restored), installedSchemaOnce);
      expect(await restored.select(restored.messages).get(), hasLength(1));
      await restored.close();
    },
  );

  test('damaged candidate already at current version converges inside the '
      'installer without a prior upgrade or manual repair', () async {
    // A shape that can exist on devices: the staged legacy database reached
    // the current schema version on an earlier attempt, so onUpgrade (and
    // its reconvergence) never runs again. The installer itself must
    // converge the candidate or the object gate rejects it forever.
    final liveFile = File(p.join(tempDirectory.path, 'live-atv.sqlite'));
    final migratedFile = File(
      p.join(tempDirectory.path, 'migrated-atv.sqlite'),
    );
    await _createPristineDatabase(liveFile);
    await _createMigratedSchemaV1Database(migratedFile);
    await _editSchema(
      migratedFile,
      (database) => database.customStatement(
        'DROP INDEX IF EXISTS sync_state_entity_type_unique',
      ),
    );
    expect(
      (await _readRawCustomIndexes(migratedFile)).map((o) => o.name),
      isNot(contains('sync_state_entity_type_unique')),
    );

    final liveDatabase = AppDatabase.forTesting(
      NativeDatabase(liveFile),
      databaseFileOverride: liveFile,
    );
    expect(await liveDatabase.closeAndReplace(migratedFile), isTrue);
    expect(await AppDatabase.finalizeInProcessInstalledRestores(), isTrue);

    expect(
      (await _readRawCustomIndexes(liveFile)).map((o) => o.name),
      contains('sync_state_entity_type_unique'),
    );
  });

  test('pristine candidate stays byte-identical after validation', () async {
    final liveFile = File(p.join(tempDirectory.path, 'live.sqlite'));
    final pristineFile = File(p.join(tempDirectory.path, 'pristine.sqlite'));
    await _createPristineDatabase(liveFile);
    await _createPristineDatabase(pristineFile);
    final bytesBefore = await pristineFile.readAsBytes();
    final schemaBefore = await _readSchemaDump(pristineFile);

    final liveDatabase = AppDatabase.forTesting(
      NativeDatabase(liveFile),
      databaseFileOverride: liveFile,
    );
    expect(await liveDatabase.closeAndReplace(pristineFile), isTrue);
    expect(await AppDatabase.finalizeInProcessInstalledRestores(), isTrue);

    expect(await pristineFile.readAsBytes(), bytesBefore);
    expect(await _readSchemaDump(pristineFile), schemaBefore);
  });
}
