// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';

class _V55Fixture extends AppDatabase {
  _V55Fixture(File file) : super.forTesting(NativeDatabase(file));

  @override
  int get schemaVersion => 55;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      for (final (name, current, old) in [
        (
          'private_file_objects',
          'format_version BETWEEN 1 AND 255 AND key_id BETWEEN 1 AND 2147483647',
          'format_version = 1 AND key_id = 1',
        ),
        (
          'private_file_operations',
          "'done','abortPending','aborted'",
          "'done'",
        ),
      ]) {
        final row = await customSelect(
          "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?",
          variables: [Variable.withString(name)],
        ).getSingle();
        final sql = row.read<String>('sql');
        expect(sql, contains(current));
        await customStatement(
          sql.replaceFirst(name, '${name}_v55').replaceFirst(current, old),
        );
        await customStatement('DROP TABLE $name');
        await customStatement('ALTER TABLE ${name}_v55 RENAME TO $name');
      }
    },
  );
}

Matcher _checkFailure() => throwsA(
  isA<SqliteException>().having(
    (error) => error.extendedResultCode,
    'extendedResultCode',
    275,
  ),
);

void main() {
  test('v55 to v56 keeps linked rows and changes only bounded CHECKs', () async {
    final root = await Directory.systemTemp.createTemp('private-v56-');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/fixture.sqlite');
    final old = _V55Fixture(file);
    await old.customStatement(
      "INSERT INTO private_file_objects (owner_namespace,object_id,revision,logical_length) VALUES ('guest','saved',7,123)",
    );
    await old.customStatement(
      "INSERT INTO private_file_operations (owner_namespace,operation_id,process_nonce,graph_generation,kind,target_object_id,target_revision) VALUES ('guest','op',? ,0,'put','saved',7)",
      ['a' * 64],
    );
    await old.customStatement(
      "INSERT INTO private_file_leases (owner_namespace,lease_id,operation_id,object_id,revision,process_nonce,graph_generation,kind) VALUES ('guest','lease','op','saved',7,?,0,'producer')",
      ['a' * 64],
    );
    await old.close();

    final db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(db.close);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      // Opening runs every later migration too; the v56 CHECKs below are
      // what this test pins.
      AppDatabase.currentSchemaVersion,
    );
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    expect(
      (await db
              .customSelect(
                "SELECT logical_length FROM private_file_objects WHERE object_id = 'saved'",
              )
              .getSingle())
          .read<int>('logical_length'),
      123,
    );
    expect(
      await db.customSelect('SELECT * FROM private_file_leases').get(),
      hasLength(1),
    );
    for (final phase in ['abortPending', 'aborted']) {
      await db.customStatement(
        'UPDATE private_file_operations SET phase = ? WHERE operation_id = ?',
        [phase, 'op'],
      );
    }
    await db.customStatement(
      "UPDATE private_file_objects SET format_version = 255, key_id = 2147483647 WHERE object_id = 'saved'",
    );
    for (final value in [0, 256]) {
      await expectLater(
        db.customStatement(
          'UPDATE private_file_objects SET format_version = ? WHERE object_id = ?',
          [value, 'saved'],
        ),
        _checkFailure(),
      );
    }
    for (final value in [0, 2147483648]) {
      await expectLater(
        db.customStatement(
          'UPDATE private_file_objects SET key_id = ? WHERE object_id = ?',
          [value, 'saved'],
        ),
        _checkFailure(),
      );
    }
    await expectLater(
      db.customStatement(
        "UPDATE private_file_operations SET phase = 'unknown' WHERE operation_id = 'op'",
      ),
      _checkFailure(),
    );
  });
}
