// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

const _tombstoneIndexes = [
  'hermes_tombstone_relay_unique',
  'hermes_tombstone_client_unique',
];

/// SQLite extended result codes for the two refused inserts.
const _constraintCheck = 275; // SQLITE_CONSTRAINT_CHECK
const _constraintUnique = 2067; // SQLITE_CONSTRAINT_UNIQUE

/// Seeds one bound agent message, then removes the v73 table and indexes.
Future<List<Map<String, Object?>>> _seedPreTombstoneFile(
  File file, {
  required int stampVersion,
}) async {
  final before = AppDatabase.forTesting(NativeDatabase(file));
  final repository = DriftHermesMessengerRepository(before);
  await repository.bindChannel(
    gatewayId: 'gateway-v73',
    localDeviceId: 'device-v73',
    channelId: 'channel-v73',
    displayName: 'Synthetic agent',
  );
  await repository.applyRemoteEventBatch(
    gatewayId: 'gateway-v73',
    nextCursor: 1,
    events: [
      HermesRemoteEvent(
        kind: HermesRemoteEventKind.message,
        channelId: 'channel-v73',
        eventId: 'event-v73',
        relayMessageId: 'relay-v73',
        sequence: 1,
        direction: HermesMessageDirection.inbound,
        text: 'retained',
        createdAt: DateTime.utc(2026, 11),
      ),
    ],
  );
  await repository.settleIconAssignments();
  for (final index in _tombstoneIndexes) {
    await before.customStatement('DROP INDEX $index');
  }
  await before.customStatement('DROP TABLE hermes_message_tombstones');
  final snapshot = await before
      .customSelect(
        "SELECT type,name,tbl_name,sql FROM sqlite_master "
        "WHERE name NOT LIKE 'sqlite_%' ORDER BY type,name",
      )
      .get();
  await before.customStatement('PRAGMA user_version = $stampVersion');
  await before.close();
  return [for (final row in snapshot) row.data];
}

Future<void> _expectRetainedRows(AppDatabase after) async {
  expect(
    (await after.customSelect('PRAGMA user_version').getSingle()).read<int>(
      'user_version',
    ),
    AppDatabase.currentSchemaVersion,
  );
  expect((await after.select(after.messages).getSingle()).content, 'retained');
  expect(
    (await after.select(after.hermesMessageBindings).getSingle())
        .relayMessageId,
    'relay-v73',
  );
  expect(
    (await after.select(after.hermesChannelBindings).getSingle())
        .lastAppliedSequence,
    1,
  );
  expect(await after.select(after.hermesMessageTombstones).get(), isEmpty);
  final indexes = await after
      .customSelect(
        "SELECT name FROM sqlite_master WHERE type='index' "
        "AND tbl_name='hermes_message_tombstones' AND sql IS NOT NULL",
      )
      .get();
  expect(
    indexes.map((row) => row.read<String>('name')),
    unorderedEquals(_tombstoneIndexes),
  );
}

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory('build').createTemp('tombstone-v73-');
  });

  tearDown(() => root.delete(recursive: true));

  test('v72 data survives v73; the tombstone table starts empty', () async {
    final file = File('${root.path}/v72.sqlite');
    final snapshot = await _seedPreTombstoneFile(file, stampVersion: 72);

    final after = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(after.close);
    await _expectRetainedRows(after);
    final upgraded = await after
        .customSelect(
          "SELECT type,name,tbl_name,sql FROM sqlite_master "
          "WHERE name NOT LIKE 'sqlite_%' "
          "AND tbl_name != 'hermes_message_tombstones' ORDER BY type,name",
        )
        .get();
    expect(upgraded.map((row) => row.data), snapshot);

    final columns = await after
        .customSelect('PRAGMA table_info(hermes_message_tombstones)')
        .get();
    expect(columns.map((row) => row.read<String>('name')), [
      'id',
      'channel_binding_id',
      'relay_message_id',
      'client_message_id',
      'deleted_at',
    ]);
    final foreignKeys = await after
        .customSelect('PRAGMA foreign_key_list(hermes_message_tombstones)')
        .get();
    expect(foreignKeys.single.read<String>('table'), 'hermes_channel_bindings');
    expect(foreignKeys.single.read<String>('on_delete'), 'CASCADE');

    final channel = await after.select(after.hermesChannelBindings).getSingle();
    await expectLater(
      after
          .into(after.hermesMessageTombstones)
          .insert(
            HermesMessageTombstonesCompanion.insert(
              channelBindingId: channel.id,
            ),
          ),
      throwsA(
        isA<SqliteException>().having(
          (error) => error.extendedResultCode,
          'extendedResultCode',
          _constraintCheck,
        ),
      ),
    );
    await after
        .into(after.hermesMessageTombstones)
        .insert(
          HermesMessageTombstonesCompanion.insert(
            channelBindingId: channel.id,
            relayMessageId: const Value('relay-deleted'),
          ),
        );
    await expectLater(
      after
          .into(after.hermesMessageTombstones)
          .insert(
            HermesMessageTombstonesCompanion.insert(
              channelBindingId: channel.id,
              relayMessageId: const Value('relay-deleted'),
            ),
          ),
      throwsA(
        isA<SqliteException>().having(
          (error) => error.extendedResultCode,
          'extendedResultCode',
          _constraintUnique,
        ),
      ),
    );
    expect(
      (await after.select(after.hermesMessageTombstones).getSingle()).deletedAt,
      isNotNull,
    );
    await after.delete(after.hermesChannelBindings).go();
    expect(await after.select(after.hermesMessageTombstones).get(), isEmpty);
  });

  test(
    'an old ladder builds Hermes indexes before the tombstone table exists',
    () async {
      // v48 recreates the Hermes index group while upgrading from v47.
      final file = File('${root.path}/v47.sqlite');
      await _seedPreTombstoneFile(file, stampVersion: 47);

      final after = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(after.close);
      await _expectRetainedRows(after);
    },
  );
}
