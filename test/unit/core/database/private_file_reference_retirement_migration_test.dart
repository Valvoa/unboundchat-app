// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/schema_migration_errors.dart';

// Exact pre-v62 reference constraint, not a v62-created table relabelled v61.
// All other v61 columns are unchanged in v62. The v60 fixture additionally
// removes the genuine v61 Hermes column before Drift stamps its old version.
const _oldReferences = '''
CREATE TABLE private_file_references (
 owner_namespace TEXT NOT NULL,
 reference_id TEXT NOT NULL,
 owner_kind TEXT NOT NULL,
 entity_id TEXT NOT NULL,
 slot TEXT NOT NULL,
 storage_kind TEXT NOT NULL DEFAULT 'legacy',
 legacy_locator TEXT,
 source_fingerprint TEXT,
 object_id TEXT,
 revision INTEGER,
 reference_version INTEGER NOT NULL DEFAULT 0,
 updated_at INTEGER NOT NULL DEFAULT (strftime('%s',CURRENT_TIMESTAMP)),
 PRIMARY KEY(owner_namespace,reference_id),
 CHECK(owner_namespace = 'guest' OR (length(owner_namespace) = 64 AND owner_namespace NOT GLOB '*[^0-9a-f]*')),
 UNIQUE(owner_namespace,owner_kind,entity_id,slot),
 FOREIGN KEY(owner_namespace,object_id,revision) REFERENCES private_file_objects(owner_namespace,object_id,revision) ON DELETE RESTRICT,
 CHECK(reference_version >= 0),
 CHECK((storage_kind = 'legacy' AND legacy_locator IS NOT NULL AND length(legacy_locator) > 0 AND source_fingerprint IS NOT NULL AND length(source_fingerprint) > 0 AND object_id IS NULL AND revision IS NULL) OR (storage_kind = 'private' AND legacy_locator IS NULL AND object_id IS NOT NULL AND revision IS NOT NULL))
)
''';
const _tables = [
  'private_file_objects',
  'private_file_references',
  'private_file_operations',
  'private_file_leases',
];

class _PriorReferences extends AppDatabase {
  _PriorReferences(File file, this.oldVersion)
    : super.forTesting(NativeDatabase(file));
  final int oldVersion;
  @override
  int get schemaVersion => oldVersion;
  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await customStatement('DROP TABLE private_file_references');
      await customStatement(_oldReferences);
      if (oldVersion == 61) {
        await customStatement(
          'ALTER TABLE hermes_message_media ADD COLUMN original_transfer_authority TEXT',
        );
      }
    },
  );
}

class _OlderReader extends AppDatabase {
  _OlderReader(File file, this.oldVersion)
    : super.forTesting(NativeDatabase(file));
  final int oldVersion;
  @override
  int get schemaVersion => oldVersion;
}

// Fault after a genuine native DROP, inside the owning migration transaction.
// The original descriptor still executes rollback and closes normally.
// Drift opening invokes BeforeOpenRunner with its original inner executor,
// bypassing QueryInterceptor; this override observes the actual owning SQL.
class _InterruptedRebuild extends AppDatabase {
  _InterruptedRebuild(File file)
    : super.forTesting(
        NativeDatabase(
          file,
          setup: (db) => db.execute('PRAGMA foreign_keys = ON'),
        ),
      );
  final failure = StateError('Synthetic v62 interruption after reference DROP');
  bool dropped = false;
  bool restoredForeignKeys = false;
  @override
  Future<void> customStatement(String statement, [List<dynamic>? args]) async {
    await super.customStatement(statement, args);
    final sql = statement.toUpperCase();
    if (sql.startsWith('DROP TABLE') &&
        sql.contains('PRIVATE_FILE_REFERENCES')) {
      dropped = true;
      throw failure;
    }
    if (sql.contains('PRAGMA FOREIGN_KEYS = ON')) {
      final actual = await customSelect('PRAGMA foreign_keys').getSingle();
      restoredForeignKeys = actual.read<int>('foreign_keys') == 1;
    }
  }
}

Future<void> _populate(AppDatabase db) async {
  final digest = 'a' * 64;
  final nonce = 'b' * 64;
  await db.customStatement(
    '''INSERT INTO private_file_objects
    (owner_namespace,object_id,revision,logical_length,logical_sha256,
     ciphertext_length,ciphertext_sha256,state,created_at,updated_at)
    VALUES ('guest','original',7,13,?,128,?,'live',11,12)''',
    [digest, digest],
  );
  await db.customStatement(
    '''INSERT INTO private_file_references
    (owner_namespace,reference_id,owner_kind,entity_id,slot,storage_kind,
     legacy_locator,source_fingerprint,reference_version,updated_at)
    VALUES ('guest','legacy-reference','projectFile','1','file_path','legacy',
     '/old/kept.bin',?,4,13)''',
    [digest],
  );
  await db.customStatement(
    '''INSERT INTO private_file_references
    (owner_namespace,reference_id,owner_kind,entity_id,slot,storage_kind,
     source_fingerprint,object_id,revision,reference_version,updated_at)
    VALUES ('guest','private-reference','workspaceCurrent','2','storage_path',
     'private',?,'original',7,9,14)''',
    [digest],
  );
  for (final kind in ['producer', 'consumer']) {
    await db.customStatement(
      '''INSERT INTO private_file_operations
      (owner_namespace,operation_id,process_nonce,graph_generation,kind,phase,
       reference_id,expected_reference_version,source_fingerprint,
       expected_references_json,target_object_id,target_revision,created_at,updated_at)
      VALUES ('guest',?, ?,5,?,'done','private-reference',9,?,?,'original',7,15,16)''',
      [
        'old-$kind',
        nonce,
        kind == 'producer' ? 'migration' : 'consumer',
        digest,
        '["immutable historical receipt"]',
      ],
    );
    await db.customStatement(
      '''INSERT INTO private_file_leases
      (owner_namespace,lease_id,operation_id,object_id,revision,process_nonce,
       graph_generation,kind,state,created_at,updated_at)
      VALUES ('guest',?,?, 'original',7,?,5,?,'closed',17,18)''',
      ['lease-$kind', 'old-$kind', nonce, kind],
    );
  }
}

Future<Map<String, List<Map<String, Object?>>>> _rows(AppDatabase db) async => {
  for (final table in _tables)
    table: (await db.customSelect('SELECT * FROM $table ORDER BY 1,2').get())
        .map((row) => row.data)
        .toList(),
};

Map<String, List<Map<String, Object?>>> _rawRows(sqlite3.Database db) => {
  for (final table in _tables)
    table: db
        .select('SELECT * FROM $table ORDER BY 1,2')
        .map((row) => Map<String, Object?>.from(row))
        .toList(),
};

Future<String> _ddl(AppDatabase db) async =>
    (await db
            .customSelect(
              "SELECT sql FROM sqlite_master WHERE name='private_file_references'",
            )
            .getSingle())
        .read<String>('sql');

String _constraints(String sql) => sql
    .substring(sql.indexOf('('))
    .replaceAll(RegExp(r'\s+'), '')
    .replaceAll('"', '')
    .toLowerCase();

Future<void> _retired(
  AppDatabase db, {
  String kind = 'retired',
  int version = 1,
  String? locator,
  String? object,
  int? revision,
  String? digest,
  bool omitDigest = false,
}) => db.customStatement(
  '''INSERT INTO private_file_references
  (owner_namespace,reference_id,owner_kind,entity_id,slot,storage_kind,
   legacy_locator,object_id,revision,reference_version,source_fingerprint)
  VALUES ('guest','retired-reference','workspaceRevision','3','storage_path',?,?,?,?,?,?)''',
  [
    kind,
    locator,
    object,
    revision,
    version,
    omitDigest ? null : digest ?? 'c' * 64,
  ],
);

void main() {
  late Directory root;
  late File file;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('private-reference-v62-');
    file = File('${root.path}/original.sqlite');
  });
  tearDown(() => root.delete(recursive: true));

  for (final version in [60, 61]) {
    test(
      'genuine populated v$version upgrades to the current schema without rewriting original FK receipts or closed leases',
      () async {
        final original = _PriorReferences(file, version);
        await _populate(original);
        expect(
          await _ddl(original),
          isNot(contains("storage_kind = 'retired'")),
        );
        expect(
          await original.columnExists(
            'hermes_message_media',
            'original_transfer_authority',
          ),
          version == 61,
        );
        await expectLater(
          _retired(original),
          throwsA(isA<sqlite3.SqliteException>()),
        );
        final before = await _rows(original);
        await original.close();
        final current = AppDatabase.forTesting(
          NativeDatabase(
            file,
            setup: (db) => db.execute('PRAGMA foreign_keys = ON'),
          ),
        );
        expect(await _rows(current), before);
        expect(
          await current.columnExists(
            'hermes_message_media',
            'original_transfer_authority',
          ),
          false,
        );
        expect(
          (await current.customSelect('PRAGMA user_version').getSingle())
              .read<int>('user_version'),
          AppDatabase.currentSchemaVersion,
        );
        expect(
          await current.customSelect('PRAGMA foreign_key_check').get(),
          isEmpty,
        );
        expect(
          (await current.customSelect('PRAGMA foreign_keys').getSingle())
              .read<int>('foreign_keys'),
          1,
        );
        await _retired(current);
        expect(
          await current.customSelect('PRAGMA foreign_key_check').get(),
          isEmpty,
        );
        final after = await _rows(current);
        final migratedDDL = await _ddl(current);
        await current.close();
        final restart = AppDatabase.forTesting(NativeDatabase(file));
        expect(await _rows(restart), after);
        await restart.close();
        final fresh = AppDatabase.forTesting(NativeDatabase.memory());
        expect(_constraints(await _ddl(fresh)), _constraints(migratedDDL));
        await fresh.close();
      },
    );
  }

  for (final invalid in [
    'zeroVersion',
    'negativeVersion',
    'legacyLocator',
    'object',
    'revision',
    'badDigest',
    'shortDigest',
    'missingDigest',
    'futureKind',
  ]) {
    test(
      'retired reference CHECK refuses exact invalid branch $invalid',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase(file));
        await _populate(db);
        await expectLater(
          _retired(
            db,
            kind: invalid == 'futureKind' ? 'future-retired' : 'retired',
            version: invalid == 'zeroVersion'
                ? 0
                : invalid == 'negativeVersion'
                ? -1
                : 1,
            locator: invalid == 'legacyLocator'
                ? '/unrelated/native/path'
                : null,
            object: invalid == 'object' ? 'original' : null,
            revision: invalid == 'revision' ? 7 : null,
            digest: invalid == 'badDigest'
                ? 'D' * 64
                : invalid == 'shortDigest'
                ? 'c' * 63
                : null,
            omitDigest: invalid == 'missingDigest',
          ),
          throwsA(isA<sqlite3.SqliteException>()),
        );
        expect(
          await db
              .customSelect(
                "SELECT * FROM private_file_references WHERE storage_kind NOT IN ('legacy','private')",
              )
              .get(),
          isEmpty,
        );
        expect(
          await db.customSelect('PRAGMA foreign_key_check').get(),
          isEmpty,
        );
        await db.close();
      },
    );
  }

  test(
    'actual reference DROP interruption rolls back61 DDL rows version and native FK enforcement',
    () async {
      final original = _PriorReferences(file, 61);
      await _populate(original);
      final before = await _rows(original);
      final ddl = await _ddl(original);
      await original.close();
      final failed = _InterruptedRebuild(file);
      final fault = failed;
      addTearDown(failed.close);
      await expectLater(
        failed.customSelect('SELECT 1').get(),
        throwsA(same(fault.failure)),
      );
      await failed.close();
      expect(fault.dropped, true);
      expect(fault.restoredForeignKeys, true);
      final raw = sqlite3.sqlite3.open(file.path);
      try {
        expect(raw.select('PRAGMA user_version').single['user_version'], 61);
        expect(
          raw
              .select(
                "SELECT sql FROM sqlite_master WHERE name='private_file_references'",
              )
              .single['sql'],
          ddl,
        );
        expect(_rawRows(raw), before);
        expect(raw.select('PRAGMA foreign_key_check'), isEmpty);
      } finally {
        raw.close();
      }
      final retry = AppDatabase.forTesting(NativeDatabase(file));
      expect(await _rows(retry), before);
      await retry.close();
    },
  );

  test(
    'an original orphan operation fails explicit FK proof and retains every original debt row at61',
    () async {
      final original = _PriorReferences(file, 61);
      await _populate(original);
      await original.customStatement(
        "UPDATE private_file_operations SET reference_id='lost-original-reference' WHERE operation_id='old-producer'",
      );
      final before = await _rows(original);
      await original.close();
      final failed = AppDatabase.forTesting(NativeDatabase(file));
      await expectLater(
        failed.customSelect('SELECT 1').get(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'cause',
            'Private reference foreign keys invalid after v62',
          ),
        ),
      );
      await failed.close();
      final raw = sqlite3.sqlite3.open(file.path);
      try {
        expect(raw.select('PRAGMA user_version').single['user_version'], 61);
        expect(_rawRows(raw), before);
        expect(raw.select('PRAGMA foreign_key_check'), isNotEmpty);
        expect(
          raw
              .select(
                "SELECT sql FROM sqlite_master WHERE name='private_file_references'",
              )
              .single['sql'],
          isNot(contains("storage_kind = 'retired'")),
        );
      } finally {
        raw.close();
      }
    },
  );

  for (final version in [60, 61]) {
    test(
      'old schema$version reader refuses the current schema before modifying native rows or user_version',
      () async {
        final current = AppDatabase.forTesting(NativeDatabase(file));
        await _populate(current);
        await _retired(current);
        final before = await _rows(current);
        await current.close();
        final old = _OlderReader(file, version);
        await expectLater(
          old.customSelect('SELECT 1').get(),
          throwsA(
            isA<SchemaDowngradeException>()
                .having(
                  (e) => e.fromVersion,
                  'original',
                  AppDatabase.currentSchemaVersion,
                )
                .having((e) => e.toVersion, 'old reader', version),
          ),
        );
        await old.close();
        final raw = sqlite3.sqlite3.open(file.path);
        try {
          expect(
            raw.select('PRAGMA user_version').single['user_version'],
            AppDatabase.currentSchemaVersion,
          );
          expect(_rawRows(raw), before);
          expect(raw.select('PRAGMA foreign_key_check'), isEmpty);
        } finally {
          raw.close();
        }
      },
    );
  }
}
