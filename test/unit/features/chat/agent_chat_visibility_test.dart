// SPDX-License-Identifier: MIT
import 'dart:io';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

void main() {
  for (final path in [
    'encrypted pairing',
    'Simple enrollment',
    'add-by-code',
    'second-device Simple topology',
  ]) {
    test(
      '$path keeps an empty root off Home and search until inbound text',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final repo = DriftHermesMessengerRepository(
          db,
          iconOwnerIsCurrent: () => false,
        );
        late final int id;
        if (path.contains('Simple')) {
          await repo.applyTopologySnapshot(
            HermesTopologySnapshot(
              localDeviceId: path.startsWith('second')
                  ? 'device-b'
                  : 'device-a',
              gateways: const [
                HermesTopologyGateway(
                  gatewayId: 'simple-agent',
                  channels: [
                    HermesTopologyChannel(
                      channelId: 'root-channel',
                      displayName: 'Root reminder',
                      archived: false,
                    ),
                  ],
                ),
              ],
            ),
          );
          id = (await db.select(db.conversations).getSingle()).id;
        } else {
          final binding = await repo.bindChannel(
            gatewayId: 'encrypted-agent',
            localDeviceId: path == 'add-by-code' ? 'device-b' : 'device-a',
            channelId: 'root-channel',
            displayName: 'Root reminder',
          );
          id = binding.conversationId;
        }
        expect(await db.select(db.hermesGatewayAccounts).get(), hasLength(1));
        final projection = ConversationListProjection(db);
        expect(
          await projection.watch(hideEmptyAgentChats: true).first,
          isEmpty,
        );
        expect(
          await projection
              .watch(hideEmptyAgentChats: true, search: 'Root')
              .first,
          isEmpty,
        );
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: id,
                role: MessageRole.assistant,
                content: 'Scheduled reminder',
                status: MessageStatus.sent,
              ),
            );
        final rows = await projection
            .watch(hideEmptyAgentChats: true, unread: {id})
            .first;
        expect(rows.single.localConversationId, id);
        expect(rows.single.unread, isTrue);
        expect(
          (await projection
                  .watch(hideEmptyAgentChats: true, search: 'reminder')
                  .first)
              .single
              .localConversationId,
          id,
        );
      },
    );
  }
  test('large Home and search use the existing conversation message index', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    for (var i = 1; i <= 30; i++) {
      await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              id: Value(i),
              title: 'Fixture $i',
              kind: Value(
                i <= 10 ? ConversationKind.hermesRelay : ConversationKind.local,
              ),
            ),
          );
    }
    await db.customStatement('''
WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<50000)
INSERT INTO messages (conversation_id, role, content, status, created_at)
SELECT 4+(x%27), 'assistant', 'Fixture message', 'sent', 1700000000+x FROM n
''');
    expect(
      (await db.customSelect('SELECT COUNT(*) AS n FROM messages').getSingle())
          .read<int>('n'),
      50000,
    );
    final rows = await ConversationListProjection(
      db,
    ).watch(hideEmptyAgentChats: true).first;
    expect(rows, hasLength(27));
    expect(
      await ConversationListProjection(
        db,
      ).watch(hideEmptyAgentChats: true, search: 'Fixture 1').first,
      isNot(contains(predicate((dynamic r) => r.localConversationId == 1))),
    );
    final plans = <String>[];
    for (final hideEmptyAgentChats in [false, true]) {
      for (final searching in [false, true]) {
        final result = await db
            .customSelect(
              'EXPLAIN QUERY PLAN ${conversationListQuerySql(searching: searching, hideEmptyAgentChats: hideEmptyAgentChats)}',
              variables: [
                if (searching) ...[
                  const Variable('%Fixture%'),
                  const Variable('%Fixture%'),
                ],
              ],
            )
            .get();
        final details = result.map((r) => r.read<String>('detail')).toList();
        final agentLookups = details.where((d) => d.contains('agent_message'));
        if (hideEmptyAgentChats) {
          final lookup = agentLookups.single;
          expect(
            lookup,
            matches(
              r'SEARCH agent_message USING (COVERING )?INDEX idx_messages_conversation',
            ),
          );
        } else {
          expect(agentLookups, isEmpty);
        }
        expect(
          details.where(
            (d) => RegExp(
              r'SCAN (messages|agent_message|m|found|latest|preview)\b',
            ).hasMatch(d),
          ),
          isEmpty,
        );
        plans.add(
          '${hideEmptyAgentChats ? "FILTERED" : "UNFILTERED"} ${searching ? "SEARCH" : "HOME"}\n${details.join("\n")}',
        );
      }
    }
    // Evidence artifact, outside the repository and containing only SQL plans.
    final dir = Directory(
      '${Directory.systemTemp.path}/unboundchat-test/conversation-list-visibility',
    );
    dir.createSync(recursive: true);
    File('${dir.path}/query-plans.txt').writeAsStringSync(plans.join('\n\n'));
  });
}
