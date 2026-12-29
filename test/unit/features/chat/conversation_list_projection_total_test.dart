// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  late AppDatabase db;
  late List<String> logs;
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    await db.close();
  });

  test('BYOK task-list preview keeps the saved row in the list', () async {
    await db.customStatement(
      "INSERT INTO conversations (id,title,created_at) VALUES (101,'Local',1700000000)",
    );
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: 101,
            role: MessageRole.assistant,
            status: MessageStatus.sent,
            content: 'The answer is ready.\n\n- [x] Checked\n- [ ] Review',
          ),
        );
    final row = (await ConversationListProjection(db).watch().first).single;
    expect(row.localConversationId, 101);
    expect(row.preview, 'The answer is ready. • ☑ Checked • ☐ Review');
    expect(logs.where((line) => line.contains('.degraded')), isEmpty);
  });

  test('null model and gateway labels use the existing engine defaults', () async {
    await db.customStatement(
      'INSERT INTO conversations (id,title,kind,created_at) VALUES '
      "(102,'Local','local',1700000000),(103,'Agent','hermesRelay',1700000000)",
    );
    await db.customStatement(
      'INSERT INTO hermes_gateway_accounts (id,gateway_id,local_device_id) '
      "VALUES (102,'gateway','device')",
    );
    await db.customStatement(
      'INSERT INTO hermes_channel_bindings (gateway_account_id,conversation_id,channel_id,display_name) '
      "VALUES (102,103,'channel','Agent')",
    );
    await db.customStatement(
      "INSERT INTO messages (conversation_id,role,content,status) VALUES (103,'assistant','Saved reply','sent')",
    );
    final rows = await ConversationListProjection(db).watch().first;
    expect(rows.first.engineLabel, 'Hermes');
    expect(rows.last.engineLabel, '');
    expect(rows.first.availability, ConversationListAvailability.unknown);
    expect(logs.where((line) => line.contains('.degraded')), isEmpty);
  });

  test(
    'unknown and non-text kinds remain reachable with a safe logged default',
    () async {
      await db.customStatement(
        'INSERT INTO conversations (id,title,kind,created_at) VALUES '
        "(104,'Future','PRIVATE future kind',1700000000),"
        "(105,'Broken',x'ff',1700000000)",
      );
      final projection = ConversationListProjection(db);
      final rows = await projection.watch().first;
      expect(rows, hasLength(2));
      expect(rows.every((row) => row.kind == ConversationKind.local), isTrue);
      expect(
        rows.every(
          (row) => row.availability == ConversationListAvailability.unknown,
        ),
        isTrue,
      );
      await projection.watch().first;
      final events = logs
          .where(
            (line) =>
                line.contains('event=chat.conversation_list_row.degraded'),
          )
          .toList();
      expect(events, hasLength(2));
      expect(
        events.every(
          (line) =>
              line.contains('field=kind') && line.contains('kind=unknown'),
        ),
        isTrue,
      );
      expect(logs.join('\n'), isNot(contains('PRIVATE')));
    },
  );

  test('bad field types and future metadata cannot drop a saved agent chat', () async {
    // Model a corrupt imported row, bypassing CHECKs in this in-memory fixture.
    await db.customStatement('PRAGMA ignore_check_constraints=ON');
    await db.customStatement(
      'INSERT INTO conversations (id,title,model_id,provider_id,kind,created_at) VALUES '
      "(106,x'ff',x'ff',x'ff','hermesRelay',1700000000)",
    );
    await db.customStatement(
      'INSERT INTO hermes_gateway_accounts (id,gateway_id,local_device_id,display_label,availability) '
      "VALUES (106,'gateway','device',x'ff','PRIVATE gateway state')",
    );
    await db.customStatement(
      'INSERT INTO hermes_channel_bindings (gateway_account_id,conversation_id,channel_id,display_name,availability,origin) '
      "VALUES (106,106,'channel','Agent',x'ff','PRIVATE origin')",
    );
    await db.customStatement(
      'INSERT INTO hermes_conversation_mutations (client_action_id,conversation_id,kind,expected_revision,payload) '
      "VALUES ('00000000-0000-0000-0000-000000000106',106,'PRIVATE mutation',0,'{}')",
    );
    await db.customStatement(
      'INSERT INTO conversation_list_states (conversation_id,archived_at) VALUES (106,1700000000.5)',
    );
    await db.customStatement(
      "INSERT INTO messages (conversation_id,role,content,status) VALUES (106,'assistant','Saved reply','sent')",
    );
    final projection = ConversationListProjection(db);
    final row = (await projection.watch(archived: true).first).single;
    expect(row.localConversationId, 106);
    expect(row.title, '');
    expect(row.engineLabel, 'Hermes');
    expect(row.archived, isTrue);
    expect(row.availability, ConversationListAvailability.unknown);
    expect(row.origin, isNull);
    expect(row.pendingMutation, isNull);
    await projection.watch(archived: true).first;
    final events = logs
        .where(
          (line) => line.contains('event=chat.conversation_list_row.degraded'),
        )
        .toList();
    expect(events, hasLength(8));
    for (final field in [
      'title',
      'model_id',
      'provider_id',
      'display_label',
      'binding_availability',
      'gateway_availability',
      'origin',
      'mutation_kind',
    ]) {
      expect(
        events.where((line) => line.contains('field=$field ')),
        hasLength(1),
      );
    }
    expect(
      events.every(
        (line) =>
            line.contains('errorCode=conversation_list_fields_invalid') &&
            line.contains('errorType=ApplicationError'),
      ),
      isTrue,
    );
    expect(logs.join('\n'), isNot(contains('PRIVATE')));
  });
}
