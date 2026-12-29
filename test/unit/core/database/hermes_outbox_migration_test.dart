// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Migrator, OrderingTerm, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v45.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';

import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = createTestDatabase();
  });

  tearDown(() => db.close());

  test('real v44 outbox rows migrate conservatively at the boundary', () async {
    final fixedNow = DateTime.utc(2026, 9, 6, 12);
    var nextClient = 0;
    final repository = DriftHermesMessengerRepository(
      db,
      clientMessageIdGenerator: () => 'client-${++nextClient}',
    );
    final binding = await repository.bindChannel(
      gatewayId: 'gateway-1',
      localDeviceId: 'device-1',
      channelId: 'channel-1',
      displayName: 'Helper',
    );
    for (final text in const ['recent', 'boundary', 'old', 'future']) {
      await repository.queueText(
        conversationId: binding.conversationId,
        text: text,
      );
    }
    final rows = await (db.select(
      db.hermesOutboxItems,
    )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
    final created = [
      fixedNow.subtract(const Duration(days: 27)),
      fixedNow.subtract(const Duration(days: 28)),
      fixedNow.subtract(const Duration(days: 29)),
      fixedNow.add(const Duration(seconds: 1)),
    ];
    for (var index = 0; index < rows.length; index++) {
      await (db.update(
        db.hermesOutboxItems,
      )..where((table) => table.id.equals(rows[index].id))).write(
        HermesOutboxItemsCompanion(
          createdAt: Value(created[index]),
          lastAttemptAt: const Value(null),
        ),
      );
    }

    await db.customStatement('DROP INDEX idx_hermes_outbox_delivery');
    await db.customStatement(
      'ALTER TABLE hermes_gateway_accounts DROP COLUMN availability',
    );
    await db.customStatement(
      'ALTER TABLE hermes_channel_bindings DROP COLUMN availability',
    );
    await db.customStatement(
      'ALTER TABLE hermes_outbox_items DROP COLUMN reason_code',
    );
    await db.customStatement(
      'ALTER TABLE hermes_outbox_items DROP COLUMN first_attempt_at',
    );
    await db.customStatement(
      'ALTER TABLE hermes_outbox_items DROP COLUMN attempt_fence',
    );
    await db.customStatement(
      'ALTER TABLE hermes_outbox_items DROP COLUMN state',
    );
    final v44Columns = await db
        .customSelect('PRAGMA table_info(hermes_outbox_items)')
        .get();
    expect(v44Columns.map((row) => row.read<String>('name')), [
      'id',
      'message_binding_id',
      'retry_count',
      'last_attempt_at',
      'next_attempt_at',
      'created_at',
      'updated_at',
    ]);

    await migrateToV45(Migrator(db), db, now: () => fixedNow);

    final migrated = await (db.select(
      db.hermesOutboxItems,
    )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
    expect(migrated.map((item) => item.state), [
      HermesOutboxState.backoff,
      HermesOutboxState.needsReview,
      HermesOutboxState.needsReview,
      HermesOutboxState.needsReview,
    ]);
    expect(migrated.map((item) => item.firstAttemptAt?.toUtc()), created);
    expect(migrated.map((item) => item.attemptFence), everyElement(1));
    expect(
      migrated.map((item) => item.reasonCode),
      everyElement(HermesOutboxReasonCode.legacyAttemptUnknown),
    );
    expect(migrated.map((item) => item.lastAttemptAt), everyElement(isNull));

    final fresh = await repository.queueText(
      conversationId: binding.conversationId,
      text: 'new v45 row',
    );
    final freshBinding =
        await (db.select(db.hermesMessageBindings)..where(
              (table) => table.localMessageId.equals(fresh.localMessageId),
            ))
            .getSingle();
    final freshOutbox =
        await (db.select(
              db.hermesOutboxItems,
            )..where((table) => table.messageBindingId.equals(freshBinding.id)))
            .getSingle();
    expect(freshOutbox.state, HermesOutboxState.queued);
    expect(freshOutbox.attemptFence, 0);
    expect(freshOutbox.firstAttemptAt, isNull);
  });

  test('normal open upgrades an on-disk v44 Hermes layout', () async {
    await db.close();
    final tempDir = await Directory.systemTemp.createTemp(
      'hermes_v44_migration_',
    );
    addTearDown(() => tempDir.delete(recursive: true));
    final file = File('${tempDir.path}/v44.sqlite');
    final wallNow = DateTime.now().toUtc();
    final fixtureNow = DateTime.fromMillisecondsSinceEpoch(
      wallNow.millisecondsSinceEpoch ~/ 1000 * 1000,
      isUtc: true,
    );
    final created = [
      fixtureNow.subtract(const Duration(days: 27)),
      fixtureNow.subtract(const Duration(days: 28)),
      fixtureNow.subtract(const Duration(days: 1)),
      fixtureNow.add(const Duration(days: 1)),
    ];

    var fileDb = AppDatabase.forTesting(NativeDatabase(file));
    var nextClient = 0;
    final repository = DriftHermesMessengerRepository(
      fileDb,
      clientMessageIdGenerator: () => 'v44-client-${++nextClient}',
    );
    final binding = await repository.bindChannel(
      gatewayId: 'v44-gateway',
      localDeviceId: 'v44-device',
      channelId: 'v44-channel',
      displayName: 'V44 helper',
    );
    for (final text in const ['recent', 'boundary', 'last-future', 'future']) {
      await repository.queueText(
        conversationId: binding.conversationId,
        text: text,
      );
    }
    final originalOutbox = await (fileDb.select(
      fileDb.hermesOutboxItems,
    )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
    for (var index = 0; index < originalOutbox.length; index++) {
      await (fileDb.update(
        fileDb.hermesOutboxItems,
      )..where((table) => table.id.equals(originalOutbox[index].id))).write(
        HermesOutboxItemsCompanion(
          createdAt: Value(created[index]),
          lastAttemptAt: index == 2
              ? Value(fixtureNow.add(const Duration(days: 1)))
              : const Value(null),
        ),
      );
    }
    final originalMessages = await (fileDb.select(
      fileDb.messages,
    )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
    final originalBindings = await (fileDb.select(
      fileDb.hermesMessageBindings,
    )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
    await fileDb.close();

    _rebuildHermesTablesAsV44(file);
    final rawV44 = sqlite.sqlite3.open(file.path);
    final v44Columns = rawV44
        .select('PRAGMA table_info(hermes_outbox_items)')
        .map((row) => row['name'])
        .toList(growable: false);
    expect(v44Columns, [
      'id',
      'message_binding_id',
      'retry_count',
      'last_attempt_at',
      'next_attempt_at',
      'created_at',
      'updated_at',
    ]);
    expect(
      rawV44
          .select('PRAGMA table_info(hermes_gateway_accounts)')
          .map((row) => row['name']),
      isNot(contains('availability')),
    );
    expect(
      rawV44
          .select('PRAGMA table_info(hermes_channel_bindings)')
          .map((row) => row['name']),
      isNot(contains('availability')),
    );
    expect(rawV44.select('PRAGMA user_version').single['user_version'], 44);
    final deliveryIndex =
        rawV44
                .select(
                  "SELECT sql FROM sqlite_master "
                  "WHERE type = 'index' AND name = 'idx_hermes_outbox_delivery'",
                )
                .single['sql']
            as String;
    expect(deliveryIndex, contains('(next_attempt_at, id)'));
    expect(deliveryIndex, isNot(contains('state')));
    rawV44.close();

    fileDb = AppDatabase.forTesting(NativeDatabase(file));
    db = fileDb;
    final migrated = await (fileDb.select(
      fileDb.hermesOutboxItems,
    )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();

    expect(
      migrated.map((item) => item.id),
      originalOutbox.map((item) => item.id),
    );
    expect(
      migrated.map((item) => item.messageBindingId),
      originalOutbox.map((item) => item.messageBindingId),
    );
    expect(migrated.map((item) => item.state), [
      HermesOutboxState.backoff,
      HermesOutboxState.needsReview,
      HermesOutboxState.needsReview,
      HermesOutboxState.needsReview,
    ]);
    expect(migrated.map((item) => item.firstAttemptAt?.toUtc()), created);
    expect(migrated.map((item) => item.attemptFence), everyElement(1));
    expect(
      migrated.map((item) => item.reasonCode),
      everyElement(HermesOutboxReasonCode.legacyAttemptUnknown),
    );
    expect(
      (await (fileDb.select(
        fileDb.messages,
      )..orderBy([(table) => OrderingTerm.asc(table.id)])).get()).map(
        (message) => (message.id, message.content),
      ),
      originalMessages.map((message) => (message.id, message.content)),
    );
    expect(
      (await (fileDb.select(
        fileDb.hermesMessageBindings,
      )..orderBy([(table) => OrderingTerm.asc(table.id)])).get()).map(
        (messageBinding) => (messageBinding.id, messageBinding.clientMessageId),
      ),
      originalBindings.map(
        (messageBinding) => (messageBinding.id, messageBinding.clientMessageId),
      ),
    );
  });
}

void _rebuildHermesTablesAsV44(File file) {
  final database = sqlite.sqlite3.open(file.path);
  try {
    database.execute('PRAGMA foreign_keys = OFF');
    database.execute('BEGIN');
    // This fixture reconstructs v44, before the v71 eligibility triggers.
    final unreadTriggers = database.select(
      "SELECT name FROM sqlite_master WHERE type='trigger' "
      "AND name LIKE 'hermes_unread_%'",
    );
    for (final row in unreadTriggers) {
      database.execute('DROP TRIGGER "${row['name']}"');
    }
    database.execute('''
      CREATE TABLE hermes_gateway_accounts_v44 (
        id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
        gateway_id TEXT NOT NULL,
        local_device_id TEXT NOT NULL,
        receive_cursor INTEGER NOT NULL DEFAULT 0,
        acknowledged_cursor INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
        updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
      )
    ''');
    database.execute('''
      INSERT INTO hermes_gateway_accounts_v44
        (id, gateway_id, local_device_id, receive_cursor,
         acknowledged_cursor, created_at, updated_at)
      SELECT id, gateway_id, local_device_id, receive_cursor,
             acknowledged_cursor, created_at, updated_at
      FROM hermes_gateway_accounts
    ''');
    database.execute('''
      CREATE TABLE hermes_channel_bindings_v44 (
        id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
        gateway_account_id INTEGER NOT NULL REFERENCES hermes_gateway_accounts(id) ON DELETE CASCADE,
        conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
        channel_id TEXT NOT NULL,
        display_name TEXT NOT NULL,
        last_applied_sequence INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
        updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
      )
    ''');
    database.execute('''
      INSERT INTO hermes_channel_bindings_v44
        (id, gateway_account_id, conversation_id, channel_id, display_name,
         last_applied_sequence, created_at, updated_at)
      SELECT id, gateway_account_id, conversation_id, channel_id, display_name,
             last_applied_sequence, created_at, updated_at
      FROM hermes_channel_bindings
    ''');
    database.execute('''
      CREATE TABLE hermes_outbox_items_v44 (
        id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
        message_binding_id INTEGER NOT NULL REFERENCES hermes_message_bindings(id) ON DELETE CASCADE,
        retry_count INTEGER NOT NULL DEFAULT 0,
        last_attempt_at INTEGER NULL,
        next_attempt_at INTEGER NULL,
        created_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER)),
        updated_at INTEGER NOT NULL DEFAULT (CAST(strftime('%s', 'now') AS INTEGER))
      )
    ''');
    database.execute('''
      INSERT INTO hermes_outbox_items_v44
        (id, message_binding_id, retry_count, last_attempt_at,
         next_attempt_at, created_at, updated_at)
      SELECT id, message_binding_id, retry_count, last_attempt_at,
             next_attempt_at, created_at, updated_at
      FROM hermes_outbox_items
    ''');
    // Remove later media children before rebuilding their legacy parents.
    for (final trigger in [
      'hermes_media_receipt_sequence_insert',
      'hermes_media_receipt_sequence_update',
      'hermes_media_immutable_identity',
      'hermes_media_binding_insert',
      'hermes_media_binding_update',
      'hermes_media_saved_insert',
      'hermes_media_saved_update',
    ]) {
      database.execute('DROP TRIGGER $trigger');
    }
    database.execute('DROP TABLE hermes_message_media');
    database.execute('DROP TABLE hermes_media_assets');
    database.execute('DROP TABLE hermes_outbox_items');
    // v73 tombstones are a later child of the channel rows rebuilt below.
    database.execute('DROP TABLE hermes_message_tombstones');
    database.execute('DROP TABLE hermes_channel_bindings');
    database.execute('DROP TABLE hermes_history_gaps');
    database.execute('DROP TABLE hermes_gateway_accounts');
    database.execute(
      'ALTER TABLE hermes_gateway_accounts_v44 '
      'RENAME TO hermes_gateway_accounts',
    );
    database.execute(
      'ALTER TABLE hermes_channel_bindings_v44 '
      'RENAME TO hermes_channel_bindings',
    );
    database.execute(
      'ALTER TABLE hermes_outbox_items_v44 RENAME TO hermes_outbox_items',
    );
    database.execute('''
      CREATE UNIQUE INDEX hermes_gateway_id_unique
      ON hermes_gateway_accounts (gateway_id)
    ''');
    database.execute('''
      CREATE UNIQUE INDEX hermes_gateway_channel_unique
      ON hermes_channel_bindings (gateway_account_id, channel_id)
    ''');
    database.execute('''
      CREATE UNIQUE INDEX hermes_channel_conversation_unique
      ON hermes_channel_bindings (conversation_id)
    ''');
    database.execute('''
      CREATE UNIQUE INDEX hermes_outbox_binding_unique
      ON hermes_outbox_items (message_binding_id)
    ''');
    database.execute('''
      CREATE INDEX idx_hermes_outbox_delivery
      ON hermes_outbox_items (next_attempt_at, id)
    ''');
    database.execute('PRAGMA user_version = 44');
    database.execute('COMMIT');
  } on Object {
    database.execute('ROLLBACK');
    rethrow;
  } finally {
    database.close();
  }
}
