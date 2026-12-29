// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/message_portability.dart';
import 'package:unboundchat/core/database/schema_migration_errors.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';

void main() {
  for (final version in [52, 62]) {
    test(
      'v$version incomplete manifest keeps its typed error and rolls back v63',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'hermes-stock-incomplete-',
        );
        addTearDown(() => root.delete(recursive: true));
        final file = File('${root.path}/old.sqlite');
        final before = AppDatabase.forTesting(NativeDatabase(file));
        try {
          await before.customSelect('SELECT 1').get();
          await before.customStatement('PRAGMA foreign_keys = OFF');
          // Retain the children so an unscoped FK check hits the broken parent.
          await before.customStatement('DROP TABLE private_file_objects');
          await before.customStatement(
            'CREATE TABLE private_file_objects (object_id TEXT)',
          );
          await before.customStatement(
            "INSERT INTO private_file_objects VALUES ('kept-original')",
          );
          await before.customStatement(
            'ALTER TABLE hermes_message_media ADD COLUMN original_transfer_authority TEXT',
          );
          await before.customStatement('PRAGMA user_version=$version');
        } finally {
          await before.close();
        }
        sqlite3.Database? native;
        final after = AppDatabase.forTesting(
          NativeDatabase(
            file,
            setup: (database) {
              native = database;
              database.execute('PRAGMA foreign_keys = ON');
            },
          ),
        );
        try {
          await expectLater(
            after.customSelect('SELECT 1').get(),
            throwsA(
              isA<SchemaMigrationIncompleteException>()
                  .having((e) => e.fromVersion, 'original version', version)
                  .having(
                    (e) => e.toVersion,
                    'target version',
                    AppDatabase.currentSchemaVersion,
                  )
                  .having(
                    (e) => e.tableName,
                    'incomplete parent',
                    'private_file_objects',
                  )
                  .having(
                    (e) => e.missingColumns,
                    'missing column',
                    contains('owner_namespace'),
                  ),
            ),
          );
          expect(
            native!.select('PRAGMA foreign_keys').single['foreign_keys'],
            1,
          );
        } finally {
          await after.close();
        }
        final raw = sqlite3.sqlite3.open(file.path);
        try {
          expect(
            raw.select('PRAGMA user_version').single['user_version'],
            version,
          );
          expect(
            raw
                .select('SELECT object_id FROM private_file_objects')
                .single['object_id'],
            'kept-original',
          );
          expect(
            raw
                .select('PRAGMA table_info(hermes_message_media)')
                .map((r) => r['name']),
            contains('original_transfer_authority'),
          );
        } finally {
          raw.close();
        }
      },
    );
  }
  for (final version in [61, 62]) {
    test(
      'v$version upgrade keeps Hermes history and media and drops old authority',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'hermes-stock-upgrade-',
        );
        addTearDown(() => root.delete(recursive: true));
        final file = File('${root.path}/old.sqlite');
        final before = AppDatabase.forTesting(NativeDatabase(file));
        late int messageId;
        late Map<String, dynamic> mediaRow;
        try {
          final repository = DriftHermesMessengerRepository(before);
          final chat = await repository.bindChannel(
            gatewayId: 'gateway',
            localDeviceId: 'device',
            channelId: 'channel',
            displayName: 'Stock',
          );
          messageId = (await repository.queueText(
            conversationId: chat.conversationId,
            text: 'keep history',
          )).localMessageId;
          await before
              .into(before.hermesMediaAssets)
              .insert(
                HermesMediaAssetsCompanion.insert(
                  assetId: '11111111-1111-4111-8111-111111111111',
                  generation: 1,
                  direction: HermesMessageDirection.outbound,
                  kind: HermesMediaKind.document,
                  mimeType: 'text/plain',
                  displayName: 'keep.txt',
                  localName: '11111111-1111-4111-8111-111111111111.uhm',
                  state: HermesMediaAssetState.staging,
                  createdAt: DateTime.utc(2026),
                  updatedAt: DateTime.utc(2026),
                ),
              );
          final channel = await before
              .select(before.hermesChannelBindings)
              .getSingle();
          final binding = await before
              .select(before.hermesMessageBindings)
              .getSingle();
          await before
              .into(before.hermesMessageMedia)
              .insert(
                HermesMessageMediaCompanion.insert(
                  assetId: '11111111-1111-4111-8111-111111111111',
                  assetGeneration: 1,
                  role: HermesMediaLinkRole.upload,
                  direction: HermesMessageDirection.outbound,
                  channelBindingId: channel.id,
                  messageBindingId: Value(binding.id),
                  mediaActionId: const Value(
                    '22222222-2222-4222-8222-222222222222',
                  ),
                  transferState: HermesMediaTransferState.pending,
                  transferFence: const Value(7),
                  cancelState: HermesMediaCancelState.none,
                  createdAt: DateTime.utc(2026),
                  updatedAt: DateTime.utc(2026),
                ),
              );
          if (!await before.columnExists(
            'hermes_message_media',
            'original_transfer_authority',
          )) {
            await before.customStatement(
              'ALTER TABLE hermes_message_media ADD COLUMN original_transfer_authority TEXT',
            );
          }
          await before.customStatement(
            "UPDATE hermes_message_media SET original_transfer_authority='old-device' ",
          );
          await before.customStatement(
            'UPDATE messages SET request_metadata=?',
            ['{"hermesTransferBinding":{"old":true},"keep":1}'],
          );
          mediaRow =
              (await before
                      .customSelect('SELECT * FROM hermes_message_media')
                      .getSingle())
                  .data
                ..remove('original_transfer_authority');
          await before.customStatement('PRAGMA user_version=$version');
        } finally {
          await before.close();
        }
        final after = AppDatabase.forTesting(NativeDatabase(file));
        try {
          final message = await (after.select(
            after.messages,
          )..where((r) => r.id.equals(messageId))).getSingle();
          expect(message.content, 'keep history');
          expect(
            (await after.customSelect('PRAGMA user_version').getSingle())
                .read<int>('user_version'),
            AppDatabase.currentSchemaVersion,
          );
          expect(
            await after.columnExists(
              'hermes_message_media',
              'original_transfer_authority',
            ),
            isFalse,
          );
          expect(
            (await after
                    .customSelect('SELECT * FROM hermes_message_media')
                    .getSingle())
                .data,
            mediaRow,
          );
          final indexes = await after
              .customSelect(
                "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='hermes_message_media'",
              )
              .get();
          expect(
            indexes.map((r) => r.read<String>('name')),
            containsAll([
              'hermes_media_upload_binding',
              'hermes_media_receipt_identity',
            ]),
          );
          // The detached import boundary still strips old exports' metadata.
          await stripDeviceLocalMessageAuthority(after);
          expect(
            (await after.select(after.messages).getSingle()).requestMetadata,
            '{"keep":1}',
          );
        } finally {
          await after.close();
        }
      },
    );
  }
}
