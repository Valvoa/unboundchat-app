// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Migrator;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v46.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = createTestDatabase();
  });

  tearDown(() => db.close());

  test('v45 rows gain conservative v46 recovery defaults', () async {
    final repository = DriftHermesMessengerRepository(db);
    await repository.bindChannel(
      gatewayId: 'legacy-gateway',
      localDeviceId: 'legacy-device',
      channelId: 'legacy-channel',
      displayName: 'Legacy helper',
    );
    await repository.applyRemoteEventBatch(
      gatewayId: 'legacy-gateway',
      nextCursor: 7,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'legacy-channel',
          eventId: 'legacy-event',
          relayMessageId: 'legacy-message',
          sequence: 7,
          direction: HermesMessageDirection.inbound,
          text: 'keep me',
          createdAt: DateTime.utc(2026, 9),
        ),
      ],
    );
    await repository.advanceAcknowledgedCursor(
      gatewayId: 'legacy-gateway',
      cursor: 5,
    );

    await db.customStatement('DROP INDEX idx_hermes_history_gap_epoch');
    await db.customStatement('DROP TABLE hermes_history_gaps');
    // v45 predates the v73 tombstones; v46 rebuilds Hermes indexes without it.
    await db.customStatement('DROP TABLE hermes_message_tombstones');
    await db.customStatement(
      'ALTER TABLE hermes_gateway_accounts '
      'DROP COLUMN restored_awaiting_recipient',
    );
    await db.customStatement(
      'ALTER TABLE hermes_gateway_accounts DROP COLUMN recovery_state',
    );
    await db.customStatement(
      'ALTER TABLE hermes_gateway_accounts DROP COLUMN pending_ack_cursor',
    );
    await db.customStatement(
      'ALTER TABLE hermes_gateway_accounts DROP COLUMN device_generation',
    );

    await migrateToV46(Migrator(db), db);
    await migrateToV46(Migrator(db), db);

    final gateway = await db.select(db.hermesGatewayAccounts).getSingle();
    expect((gateway.receiveCursor, gateway.acknowledgedCursor), (7, 5));
    expect(gateway.deviceGeneration, isNull);
    expect(gateway.pendingAckCursor, isNull);
    expect(gateway.recoveryState, HermesRecoveryState.normal);
    expect(gateway.restoredAwaitingRecipient, isFalse);
    expect(await db.select(db.hermesHistoryGaps).get(), isEmpty);
    final index = await db
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type = 'index' "
          "AND name = 'idx_hermes_history_gap_epoch'",
        )
        .getSingle();
    expect(index.read<String>('name'), 'idx_hermes_history_gap_epoch');
  });

  test('fresh schema has 67 declared tables and cursor checks', () async {
    expect(db.allTables, hasLength(67));
    expect(
      db.allTables.map((table) => table.actualTableName),
      containsAll({
        'hermes_history_gaps',
        'hermes_conversation_mutations',
        'conversation_list_states',
        'conversation_preferences',
        'hermes_message_rich_states',
        'hermes_message_prompt_states',
        'agent_permission_pauses',
        'ssh_targets',
        'ssh_chat_grants',
        'workspace_publication_stages',
        'local_file_cleanup_intents',
        'agent_scheduled_deliveries',
        'hermes_message_tombstones',
      }),
    );
    final receiptColumns = await db
        .customSelect('PRAGMA table_info(hermes_message_media)')
        .get();
    expect(
      receiptColumns.map((row) => row.read<String>('name')),
      isNot(contains('original_transfer_authority')),
    );
    await expectLater(
      db.customStatement(
        'INSERT INTO hermes_gateway_accounts '
        '(gateway_id, local_device_id, pending_ack_cursor) '
        "VALUES ('g', 'd', 0)",
      ),
      throwsA(anything),
    );
    await db.customStatement(
      'INSERT INTO hermes_gateway_accounts '
      '(gateway_id, local_device_id) '
      "VALUES ('g', 'd')",
    );
    final gatewayId =
        (await db.select(db.hermesGatewayAccounts).getSingle()).id;
    await expectLater(
      db.customStatement(
        'INSERT INTO hermes_history_gaps '
        '(gateway_account_id, recipient_id, device_generation, '
        'from_exclusive, through_cursor) '
        "VALUES (?, 'r', 'e', 1, 1)",
        [gatewayId],
      ),
      throwsA(anything),
    );
  });
}
