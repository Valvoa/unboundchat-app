// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Migrator;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v61.dart';

import '../../../helpers/test_data_builders.dart';

void main() {
  late Directory root;
  late File file;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('hermes-authority-migration-');
    file = File('${root.path}/legacy.sqlite');
  });
  tearDown(() => root.delete(recursive: true));

  test(
    'v60 receipt rows gain nullable bounded authority without fabricated approval',
    () async {
      await AppDatabase.editBackupSnapshot(file, (db) async {
        await db.customStatement(
          'CREATE TABLE hermes_message_media (id INTEGER PRIMARY KEY, event_id TEXT, transfer_fence INTEGER)',
        );
        await db.customStatement(
          "INSERT INTO hermes_message_media VALUES (1,'old-receipt',7)",
        );
        await migrateToV61(Migrator(db), db);
        var row = await db
            .customSelect('SELECT * FROM hermes_message_media')
            .getSingle();
        expect(row.data, {
          'id': 1,
          'event_id': 'old-receipt',
          'transfer_fence': 7,
          'original_transfer_authority': null,
        });
        const original =
            '{"hermesTransferBinding":{"version":1,"grantId":"old"}}';
        await db.customStatement(
          'UPDATE hermes_message_media SET original_transfer_authority=?',
          [original],
        );
        await migrateToV61(Migrator(db), db);
        row = await db
            .customSelect('SELECT * FROM hermes_message_media')
            .getSingle();
        expect(row.data['original_transfer_authority'], original);
        for (final valid in ['x' * 8192, '\u00e9' * 4096]) {
          await db.customStatement(
            'UPDATE hermes_message_media SET original_transfer_authority=?',
            [valid],
          );
          expect(
            (await db
                    .customSelect(
                      'SELECT original_transfer_authority FROM hermes_message_media',
                    )
                    .getSingle())
                .data['original_transfer_authority'],
            valid,
          );
        }
        await db.customStatement(
          'UPDATE hermes_message_media SET original_transfer_authority=?',
          [original],
        );
        for (final invalid in ['', 'x' * 8193, '\u00e9' * 4097]) {
          await expectLater(
            db.customStatement(
              'UPDATE hermes_message_media SET original_transfer_authority=?',
              [invalid],
            ),
            throwsA(isA<Exception>()),
          );
        }
        await expectLater(
          db.customStatement(
            "UPDATE hermes_message_media SET original_transfer_authority=x'0102'",
          ),
          throwsA(isA<Exception>()),
        );
        expect(
          (await db
                  .customSelect(
                    'SELECT original_transfer_authority FROM hermes_message_media',
                  )
                  .getSingle())
              .data['original_transfer_authority'],
          original,
        );
      });
    },
  );

  test(
    'actual v60 database upgrade preserves history and schema60 publication ledger',
    () async {
      final before = AppDatabase.forTesting(NativeDatabase(file));
      late int messageId;
      late Map<String, dynamic> retainedStage;
      late String publicationDDL;
      try {
        final conversation = await insertTestConversation(
          before,
          title: 'schema60 history',
        );
        messageId = (await insertTestMessage(
          before,
          conversationId: conversation.id,
          content: 'retained migration history',
        )).id;
        await before.customStatement(
          'INSERT INTO workspace_publication_stages '
          '(stage_uuid,partition_key,captured_generation,storage_kind,root_id,file_uuid,locator,temporary_locator,phase,created_at) '
          "VALUES ('11111111-1111-1111-1111-111111111111','guest',7,'workspace','home','22222222-2222-2222-2222-222222222222','files/owned','stages/owned','cleanupPending',123)",
        );
        retainedStage =
            (await before
                    .customSelect('SELECT * FROM workspace_publication_stages')
                    .getSingle())
                .data;
        publicationDDL =
            (await before
                    .customSelect(
                      "SELECT sql FROM sqlite_master WHERE type='table' AND name='workspace_publication_stages'",
                    )
                    .getSingle())
                .read<String>('sql');
        await before.customStatement('PRAGMA user_version=60');
      } finally {
        await before.close();
      }
      final after = AppDatabase.forTesting(NativeDatabase(file));
      try {
        final row = await (after.select(
          after.messages,
        )..where((row) => row.id.equals(messageId))).getSingle();
        expect(row.content, 'retained migration history');
        expect(await after.tableExists('workspace_publication_stages'), isTrue);
        expect(
          (await after
                  .customSelect('SELECT * FROM workspace_publication_stages')
                  .getSingle())
              .data,
          retainedStage,
        );
        expect(
          (await after
                  .customSelect(
                    "SELECT sql FROM sqlite_master WHERE type='table' AND name='workspace_publication_stages'",
                  )
                  .getSingle())
              .read<String>('sql'),
          publicationDDL,
        );
        expect(
          await after.columnExists(
            'hermes_message_media',
            'original_transfer_authority',
          ),
          isFalse,
        );
        expect(
          (await after.customSelect('PRAGMA user_version').getSingle())
              .read<int>('user_version'),
          AppDatabase.currentSchemaVersion,
        );
      } finally {
        await after.close();
      }
    },
  );
}
