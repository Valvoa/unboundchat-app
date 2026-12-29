// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';

import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;

  setUp(() {
    db = createTestDatabase();
  });

  tearDown(() => db.close());

  test('conversation kind is non-null and defaults to local', () async {
    final columns = await db
        .customSelect('PRAGMA table_info(conversations)')
        .get();
    final kind = columns.singleWhere(
      (row) => row.read<String>('name') == 'kind',
    );

    expect(kind.read<int>('notnull'), 1);
    expect(kind.read<String?>('dflt_value'), "'local'");
    final id = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Local conversation'));
    final conversation = await (db.select(
      db.conversations,
    )..where((table) => table.id.equals(id))).getSingle();
    expect(conversation.kind, ConversationKind.local);
  });

  test('Hermes tables expose no credential-bearing column', () async {
    const tables = [
      'hermes_gateway_accounts',
      'hermes_channel_bindings',
      'hermes_message_bindings',
      'hermes_message_tombstones',
      'hermes_message_rich_states',
      'hermes_message_prompt_states',
      'hermes_outbox_items',
      'hermes_history_gaps',
      'hermes_media_assets',
      'hermes_message_media',
      'hermes_conversation_mutations',
      'conversation_list_states',
    ];
    const forbiddenParts = [
      'authorization',
      'auth_header',
      'secret',
      '_token',
      'delivery_key',
      'enrollment',
      'tenant',
      'header',
      'credential',
      'sync_id',
      'pending_sync',
      'local_revision',
      'is_deleted',
    ];

    final repository = DriftHermesMessengerRepository(
      db,
      clientMessageIdGenerator: () => 'client-1',
    );
    final binding = await repository.bindChannel(
      gatewayId: 'gateway-1',
      localDeviceId: 'device-1',
      channelId: 'channel-1',
      displayName: 'Hermes helper',
    );
    await repository.queueText(
      conversationId: binding.conversationId,
      text: 'message text stays outside the outbox',
    );

    final storedStrings = <String>{};
    for (final table in tables) {
      final columns = await db.customSelect('PRAGMA table_info($table)').get();
      expect(columns, isNotEmpty, reason: '$table must exist');
      final names = columns.map((row) => row.read<String>('name')).toList();
      for (final name in names) {
        expect(
          forbiddenParts.where(name.contains),
          isEmpty,
          reason: '$table.$name must not hold credentials',
        );
      }
      expect(names, isNot(contains('content')));
      expect(names, isNot(contains('text')));
      if (table == 'hermes_outbox_items') {
        expect(names, isNot(contains('local_message_id')));
        expect(names, isNot(contains('client_message_id')));
        expect(
          names,
          containsAll({
            'message_binding_id',
            'state',
            'attempt_fence',
            'first_attempt_at',
            'reason_code',
            'retry_count',
            'last_attempt_at',
            'next_attempt_at',
            'created_at',
            'updated_at',
          }),
        );
      }
      if (table == 'hermes_gateway_accounts') {
        expect(
          names,
          containsAll({
            'device_generation',
            'pending_ack_cursor',
            'recovery_state',
            'restored_awaiting_recipient',
          }),
        );
      }
      if (table == 'hermes_channel_bindings') {
        expect(
          names,
          containsAll({'remote_parent_known', 'remote_parent_channel_id'}),
        );
      }
      final rows = await db.customSelect('SELECT * FROM $table').get();
      storedStrings.addAll(
        rows.expand((row) => row.data.values.whereType<String>()),
      );
    }
    expect(storedStrings, {
      'gateway-1',
      'device-1',
      'unknown',
      'channel-1',
      'Hermes helper',
      'user',
      'outbound',
      'client-1',
      'queued',
      'normal',
      'legacyUnresolved',
      'legacy',
    });
  });

  test('Hermes uniqueness indexes are installed', () async {
    final rows = await db
        .customSelect("SELECT name FROM sqlite_master WHERE type = 'index'")
        .get();
    final names = rows.map((row) => row.read<String>('name')).toSet();

    expect(
      names,
      containsAll({
        'hermes_gateway_id_unique',
        'hermes_gateway_channel_unique',
        'hermes_channel_conversation_unique',
        'hermes_local_message_unique',
        'hermes_event_id_unique',
        'hermes_channel_relay_message_unique',
        'hermes_client_message_id_unique',
        'hermes_tombstone_relay_unique',
        'hermes_tombstone_client_unique',
        'hermes_outbox_binding_unique',
        'idx_hermes_history_gap_epoch',
        'idx_conversation_mutation_pending',
        'idx_conversation_list_archived',
      }),
    );
    expect(names, isNot(contains('hermes_outbox_message_unique')));
    expect(names, isNot(contains('hermes_outbox_client_message_id_unique')));

    Future<List<String>> indexColumns(String indexName) async {
      final columns = await db
          .customSelect('PRAGMA index_info($indexName)')
          .get();
      return columns.map((row) => row.read<String>('name')).toList();
    }

    expect(await indexColumns('hermes_event_id_unique'), [
      'channel_binding_id',
      'event_id',
    ]);
    expect(await indexColumns('hermes_client_message_id_unique'), [
      'channel_binding_id',
      'client_message_id',
    ]);
  });

  test('Hermes foreign keys cascade binding and outbox rows', () async {
    final repository = DriftHermesMessengerRepository(
      db,
      clientMessageIdGenerator: () => 'client-1',
    );
    final conversation = await repository.bindChannel(
      gatewayId: 'gateway-1',
      localDeviceId: 'device-1',
      channelId: 'channel-1',
      displayName: 'Hermes helper',
    );
    final queued = await repository.queueText(
      conversationId: conversation.conversationId,
      text: 'cascade me',
    );
    final messageBinding = await db
        .select(db.hermesMessageBindings)
        .getSingle();
    await db
        .into(db.hermesMessageRichStates)
        .insert(
          HermesMessageRichStatesCompanion.insert(
            messageBindingId: Value(messageBinding.id),
          ),
        );
    await db
        .into(db.hermesMessagePromptStates)
        .insert(
          HermesMessagePromptStatesCompanion.insert(
            messageBindingId: Value(messageBinding.id),
            appliedEventId: 'prompt-event',
            appliedSequence: 1,
            promptId: 'abcdef.12345678',
            kind: HermesStoredPromptKind.approval,
            body: 'Allow this action?',
            optionsJson:
                '[{"id":"once","label":"Allow Once","style":"primary"},'
                '{"id":"deny","label":"Deny","style":"danger"}]',
            serverState: HermesStoredPromptState.open,
            ownerEvidence: HermesStoredPromptOwnerEvidence.matching,
          ),
        );

    await (db.delete(
      db.messages,
    )..where((table) => table.id.equals(queued.localMessageId))).go();

    expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
    expect(await db.select(db.hermesMessageRichStates).get(), isEmpty);
    expect(await db.select(db.hermesMessagePromptStates).get(), isEmpty);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    expect(await db.select(db.hermesChannelBindings).get(), hasLength(1));

    await (db.delete(
      db.conversations,
    )..where((table) => table.id.equals(conversation.conversationId))).go();
    expect(await db.select(db.hermesChannelBindings).get(), isEmpty);
    expect(await db.select(db.hermesGatewayAccounts).get(), hasLength(1));

    final rebound = await repository.bindChannel(
      gatewayId: 'gateway-1',
      localDeviceId: 'device-1',
      channelId: 'channel-1',
      displayName: 'Hermes helper',
    );
    await repository.queueText(
      conversationId: rebound.conversationId,
      text: 'gateway cascade',
    );
    final gateway = await db.select(db.hermesGatewayAccounts).getSingle();
    await db
        .into(db.hermesHistoryGaps)
        .insert(
          HermesHistoryGapsCompanion.insert(
            gatewayAccountId: gateway.id,
            recipientId: '11111111-1111-4111-8111-111111111111',
            deviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
            fromExclusive: 1,
            throughCursor: 2,
          ),
        );
    await db.delete(db.hermesGatewayAccounts).go();

    expect(await db.select(db.hermesChannelBindings).get(), isEmpty);
    expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
    expect(await db.select(db.hermesMessageRichStates).get(), isEmpty);
    expect(await db.select(db.hermesMessagePromptStates).get(), isEmpty);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    expect(await db.select(db.hermesHistoryGaps).get(), isEmpty);
    expect(await db.select(db.conversations).get(), hasLength(1));
    expect(await db.select(db.messages).get(), hasLength(1));
  });
}
