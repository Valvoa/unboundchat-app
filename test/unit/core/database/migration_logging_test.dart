// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_steps.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'failing migration logs its version boundary and still throws',
    () async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);
      await database.customSelect('SELECT 1').get();

      // Induce a genuine step failure. v12 deduplicates `sync_state`, so
      // removing the table makes that step — and only that step — fail.
      //
      // This test used to induce its failure by replaying the ladder from
      // version 3 over an already-current schema, relying on v4's
      // `ALTER TABLE messages ADD COLUMN prompt_tokens` raising
      // "duplicate column name". That is the interrupted-migration crash that
      // permanently bricked databases in the field, and the ladder is now
      // guarded against it, so replaying no longer throws. The behaviour under
      // test here — a failing step reports its boundary and suppresses the
      // success event — is unchanged; only the way the failure is provoked had
      // to move to something that is still legitimately fatal.
      await database.customStatement('DROP TABLE sync_state');

      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await expectLater(
        runMigrationSteps(Migrator(database), database, 11),
        throwsA(isA<SqliteException>()),
      );

      expect(
        logLines,
        contains(
          allOf(
            contains('event=storage.schema_migration_step.failed'),
            contains('fromVersion=11'),
            contains('toVersion=12'),
            contains('step=12'),
            contains('errorRuntimeType=ApplicationError'),
            contains('errorCode=unknown_storage'),
          ),
        ),
      );
      expect(logLines.join('\n'), isNot(contains('no such table')));
      expect(logLines.join('\n'), isNot(contains('detail=')));
      expect(
        logLines,
        isNot(contains(contains('event=storage.schema_migration.ok'))),
      );
    },
  );

  test(
    'replaying the ladder over an applied schema no longer throws',
    () async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);
      await database.customSelect('SELECT 1').get();

      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      // The exact scenario that used to brick databases: every step from 4
      // onwards re-runs against effects that already exist.
      await runMigrationSteps(Migrator(database), database, 3);

      expect(
        logLines,
        contains(contains('event=storage.schema_migration.ok')),
        reason: 'a guarded replay must complete, not fail',
      );
      expect(
        logLines,
        isNot(contains(contains('event=storage.schema_migration_step.failed'))),
      );
    },
  );

  test('terminal migration observation fires on a no-op open', () async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-noop-migration-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/database.sqlite');
    final seed = AppDatabase.forTesting(NativeDatabase(file));
    await seed.customSelect('SELECT 1').get();
    await seed.close();

    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);

    await reopened.customSelect('SELECT 1').get();

    final line = logLines.singleWhere(
      (line) => line.contains('event=storage.schema_migration.observed'),
    );
    expect(line, contains('from=${AppDatabase.currentSchemaVersion}'));
    expect(line, contains('to=${AppDatabase.currentSchemaVersion}'));
    expect(line, contains('elapsedMs='));
    expect(
      logLines,
      isNot(contains(contains('event=storage.schema_migration.started'))),
      reason:
          'a current schema must prove the no-op path, not replay the ladder',
    );
  });
}
