// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

const listPerformanceBody = r'''# A representative answer

- [x] Read the notes
- [ ] Check the next step

Some **bold** and _italic_ text, [a link](https://example.com), and $\frac{a}{b}$.

```ui
{"type":"table","columns":[{"label":"Task"},{"label":"State"}],"rows":[["Check","Ready"]]}
```
''';

/// Representative saved data, never a claim about live agent availability.
Future<void> seedListPerformanceDatabase(AppDatabase db) async {
  final existing = await db.select(db.conversations).get();
  final firstId = existing.fold(0, (id, row) => row.id > id ? row.id : id) + 1;
  final extraHermes =
      5 -
      existing.where((row) => row.kind == ConversationKind.hermesRelay).length;
  final lastMessage =
      await (db.select(db.messages)
            ..orderBy([(row) => OrderingTerm.desc(row.id)])
            ..limit(1))
          .getSingleOrNull();
  final lastBinding =
      await (db.select(db.hermesChannelBindings)
            ..orderBy([(row) => OrderingTerm.desc(row.id)])
            ..limit(1))
          .getSingleOrNull();
  var nextMessageId = (lastMessage?.id ?? 0) + 1;
  final firstBindingId = (lastBinding?.id ?? 0) + 1;
  final gateway = await db
      .into(db.hermesGatewayAccounts)
      .insert(
        HermesGatewayAccountsCompanion.insert(
          gatewayId: 'perf-gateway',
          localDeviceId: 'perf-device',
        ),
      );
  await db.transaction(() async {
    await db.batch((batch) {
      for (var index = 0; index < 540 - existing.length; index++) {
        final chat = firstId + index;
        batch.insert(
          db.conversations,
          ConversationsCompanion.insert(
            id: Value(chat),
            title: 'Representative chat $chat',
            kind: Value(
              index < extraHermes
                  ? ConversationKind.hermesRelay
                  : ConversationKind.local,
            ),
            createdAt: Value(DateTime.utc(2026)),
          ),
        );
        if (index < extraHermes) {
          batch.insert(
            db.hermesChannelBindings,
            HermesChannelBindingsCompanion.insert(
              id: Value(firstBindingId + index),
              gatewayAccountId: gateway,
              conversationId: chat,
              channelId: 'perf-channel-$chat',
              displayName: 'Representative agent $chat',
            ),
          );
        }
        for (var message = 0; message < 20; message++) {
          final messageId = nextMessageId++;
          final createdAt = DateTime.utc(2026).add(Duration(seconds: message));
          batch.insert(
            db.messages,
            MessagesCompanion.insert(
              id: Value(messageId),
              conversationId: chat,
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              content: '$listPerformanceBody\nMessage $message',
              createdAt: Value(createdAt),
            ),
          );
          if (index < extraHermes) {
            batch.insert(
              db.hermesMessageBindings,
              HermesMessageBindingsCompanion.insert(
                channelBindingId: firstBindingId + index,
                localMessageId: messageId,
                author: HermesMessageAuthor.assistant,
                direction: HermesMessageDirection.inbound,
                relayMessageId: Value('perf-message-$messageId'),
                relayCreatedAtMs: Value(createdAt.millisecondsSinceEpoch),
                sequence: Value(message + 1),
              ),
            );
          }
        }
      }
    });
  });
}
