// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

Future<void> _drain() async {
  for (var i = 0; i < 12; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  for (final scenario in [
    'transcript',
    'delivery',
    'channel_metadata',
    'other_gateway',
    'missed_notices',
  ]) {
    test('Hermes $scenario ignores unrelated background changes', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(db);
      final binding = await repository.bindChannel(
        gatewayId: 'representative-gateway',
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: 'representative-channel',
        displayName: 'Representative agent',
      );
      final channel =
          await (db.select(db.hermesChannelBindings)
                ..where((t) => t.conversationId.equals(binding.conversationId)))
              .getSingle();
      final other = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Other'));
      await db.transaction(() async {
        for (var i = 0; i < 300; i++) {
          final id = await db
              .into(db.messages)
              .insert(
                MessagesCompanion.insert(
                  conversationId: binding.conversationId,
                  role: MessageRole.assistant,
                  status: MessageStatus.sent,
                  content: 'Representative $i',
                ),
              );
          await db
              .into(db.hermesMessageBindings)
              .insert(
                HermesMessageBindingsCompanion.insert(
                  channelBindingId: channel.id,
                  localMessageId: id,
                  author: HermesMessageAuthor.assistant,
                  direction: HermesMessageDirection.inbound,
                  relayMessageId: Value('message-$i'),
                  sequence: Value(i + 1),
                ),
              );
        }
      });

      final transcripts = <List<HermesConversationMessage>>[];
      final deliveries = <HermesConversationDelivery>[];
      final notices = <Object>[];
      final noticeCase = scenario == 'missed_notices';
      final transcriptCase =
          scenario == 'transcript' || scenario == 'channel_metadata';
      final sub = noticeCase
          ? repository
                .watchMissedMessages(binding.conversationId)
                .listen(notices.add)
          : transcriptCase
          ? repository
                .watchRichConversationMessages(binding.conversationId)
                .listen(transcripts.add)
          : repository
                .watchConversationDelivery(binding.conversationId)
                .listen(deliveries.add);
      addTearDown(sub.cancel);
      await _drain();
      int snapshots() => noticeCase
          ? notices.length
          : transcriptCase
          ? transcripts.length
          : deliveries.length;
      expect(snapshots(), 1);
      switch (scenario) {
        case 'transcript':
        case 'delivery':
        case 'missed_notices':
          for (var i = 0; i < 20; i++) {
            await db
                .into(db.messages)
                .insert(
                  MessagesCompanion.insert(
                    conversationId: other,
                    role: MessageRole.assistant,
                    status: MessageStatus.sent,
                    content: 'Background $i',
                  ),
                );
          }
        case 'channel_metadata':
          await (db.update(
            db.hermesChannelBindings,
          )..where((t) => t.id.equals(channel.id))).write(
            const HermesChannelBindingsCompanion(
              displayName: Value('Changed cached name'),
            ),
          );
        default:
          repository.setGatewayCatchingUp(
            'unrelated-gateway',
            catchingUp: true,
          );
      }
      await _drain();
      expect(snapshots(), 1);
      if (noticeCase) {
        expect(notices.single, isEmpty);
      } else if (transcriptCase) {
        final oldPage = transcripts.single;
        await (db.update(db.messages)
              ..where((t) => t.id.equals(oldPage.first.message.id)))
            .write(const MessagesCompanion(content: Value('Edited')));
        await _drain();
        expect(transcripts, hasLength(2));
        expect(transcripts.last.first.message.content, 'Edited');
        for (var i = 1; i < oldPage.length; i++) {
          expect(
            transcripts.last[i],
            same(oldPage[i]),
            reason: 'an edit must retain every unchanged rich row',
          );
        }
      } else if (scenario == 'delivery') {
        await (db.update(
          db.hermesGatewayAccounts,
        )..where((t) => t.id.equals(channel.gatewayAccountId))).write(
          const HermesGatewayAccountsCompanion(
            availability: Value(HermesGatewayAvailability.unavailable),
          ),
        );
        await _drain();
        expect(deliveries, hasLength(2));
        expect(
          deliveries.last.availability,
          HermesConversationAvailability.unavailable,
        );
      } else {
        repository.setGatewayCatchingUp(binding.gatewayId, catchingUp: true);
        await _drain();
        expect(deliveries, hasLength(2));
        expect(deliveries.last.catchingUp, isTrue);
        repository.setGatewayCatchingUp(binding.gatewayId, catchingUp: false);
        await _drain();
        expect(deliveries, hasLength(3));
        expect(deliveries.last.catchingUp, isFalse);
      }
    });
  }
}
