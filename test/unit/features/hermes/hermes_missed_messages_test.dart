// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/database/database.dart' show MessagesCompanion;

import '../../../helpers/test_database.dart';

const _recipient = '11111111-1111-4111-8111-111111111111';
const _generation = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

void main() {
  test(
    'gap counts stay in their chat, add until shown, and survive reload',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(db);
      final first = await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: _recipient,
        channelId: 'one',
        displayName: 'One',
      );
      final second = await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: _recipient,
        channelId: 'two',
        displayName: 'Two',
      );
      var state = await repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'gateway',
          registeredRecipientId: _recipient,
          registeredDeviceGeneration: _generation,
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: _recipient,
            deviceGeneration: null,
          ),
        ),
      );
      state = await repository.persistNormalGap(
        HermesRecoveryGapPage(
          fence: state.fence,
          fromExclusive: 0,
          throughCursor: 5,
          missed: const {'one': 3, 'two': 2},
        ),
      );
      state = await repository.persistNormalGap(
        HermesRecoveryGapPage(
          fence: state.fence,
          fromExclusive: 5,
          throughCursor: 9,
          missed: const {'one': 4},
        ),
      );
      final reloaded = DriftHermesMessengerRepository(db);
      final notices = await reloaded
          .watchMissedMessages(first.conversationId)
          .first;
      expect(notices.single.messageCount, 7);
      expect(notices.single.afterMessageId, 0);
      expect(
        (await reloaded.watchMissedMessages(second.conversationId).first)
            .single
            .messageCount,
        2,
      );
      expect(state.historyGaps.single.missed, {'one': 7, 'two': 2});
      expect(state.receiveCursor, 9);
      expect(state.acknowledgedCursor, 0);
      expect(state.pendingAckCursor, isNull);

      await reloaded.markMissedMessagesShown(
        first.conversationId,
        notices.single.id,
        expectedMessageCount: 6,
      );
      state = await reloaded.persistNormalGap(
        HermesRecoveryGapPage(
          fence: state.fence,
          fromExclusive: 9,
          throughCursor: 10,
          missed: const {'one': 1},
        ),
      );
      final stillPending =
          (await reloaded.watchMissedMessages(first.conversationId).first)
              .single;
      expect(stillPending.messageCount, 8);
      expect(stillPending.id, notices.single.id);
      await reloaded.markMissedMessagesShown(
        first.conversationId,
        notices.single.id,
        expectedMessageCount: 8,
      );
      state = await reloaded.persistNormalGap(
        HermesRecoveryGapPage(
          fence: state.fence,
          fromExclusive: 10,
          throughCursor: 11,
          missed: const {'one': 1},
        ),
      );
      final shown = await reloaded
          .watchMissedMessages(first.conversationId)
          .first;
      expect(shown.map((entry) => entry.messageCount), [8, 1]);
      expect(shown.first.id, notices.single.id);
      expect(shown.first.afterMessageId, notices.single.afterMessageId);
    },
  );
  test(
    'repair does not count twice and later events do not move the notice',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(db);
      final binding = await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: _recipient,
        channelId: 'one',
        displayName: 'One',
      );
      var state = await repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'gateway',
          registeredRecipientId: _recipient,
          registeredDeviceGeneration: _generation,
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: _recipient,
            deviceGeneration: null,
          ),
        ),
      );
      state = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: state.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [_event(1)],
        ),
      );
      final before =
          (await repository
                  .watchConversationMessages(binding.conversationId)
                  .first)
              .single
              .id;
      await repository.queueText(
        conversationId: binding.conversationId,
        text: 'A local message still waiting to reach the relay',
      );
      state = await repository.persistNormalGap(
        HermesRecoveryGapPage(
          fence: state.fence,
          fromExclusive: 1,
          throughCursor: 5,
          missed: const {'one': 3, 'later-bound': 2},
        ),
      );
      final notice =
          (await repository.watchMissedMessages(binding.conversationId).first)
              .single;
      expect(notice.afterMessageId, before);
      state = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: state.fence,
          requestedAfterCursor: 5,
          nextCursor: 6,
          events: [_event(6)],
        ),
      );
      state = await repository.persistRepairGap(
        HermesRecoveryGapPage(
          fence: state.fence,
          fromExclusive: 1,
          throughCursor: 5,
          missed: const {'one': 3, 'later-bound': 2, 'enriched': 1},
        ),
        lastRealCursor: 1,
      );
      final replayed =
          (await repository.watchMissedMessages(binding.conversationId).first)
              .single;
      expect(
        (replayed.id, replayed.messageCount, replayed.afterMessageId),
        (notice.id, 3, before),
      );
      expect(
        (state.receiveCursor, state.pendingAckCursor, state.acknowledgedCursor),
        (6, 6, 0),
      );
      final late = await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: _recipient,
        channelId: 'later-bound',
        displayName: 'Later',
      );
      expect(
        (await repository.watchMissedMessages(late.conversationId).first)
            .single
            .messageCount,
        2,
      );
      final enriched = await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: _recipient,
        channelId: 'enriched',
        displayName: 'Enriched',
      );
      expect(
        (await repository.watchMissedMessages(enriched.conversationId).first)
            .single
            .messageCount,
        1,
      );
      expect(await db.select(db.syncQueue).get(), isEmpty);
      final channelMessages = await repository
          .watchConversationMessages(binding.conversationId)
          .first;
      expect(channelMessages.map((message) => message.role), [
        MessageRole.assistant,
        MessageRole.assistant,
        MessageRole.user,
      ]);
      final changes = StreamIterator(
        repository.watchMissedMessages(binding.conversationId),
      );
      try {
        expect(await changes.moveNext(), isTrue);
        expect(changes.current.single.afterMessageId, before);
        await (db.update(db.messages)
              ..where((table) => table.id.equals(before)))
            .write(const MessagesCompanion(isDeleted: Value(true)));
        expect(await changes.moveNext(), isTrue);
        expect(changes.current.single.messageCount, 3);
        expect(changes.current.single.afterMessageId, 0);
      } finally {
        await changes.cancel();
      }
      await repository.markMissedMessagesShown(
        binding.conversationId,
        notice.id,
        expectedMessageCount: 3,
      );
      state = await repository.persistRepairGap(
        HermesRecoveryGapPage(
          fence: state.fence,
          fromExclusive: 1,
          throughCursor: 8,
          missed: const {'one': 5},
        ),
        lastRealCursor: 1,
      );
      final expanded = await repository
          .watchMissedMessages(binding.conversationId)
          .first;
      expect(expanded.map((entry) => entry.messageCount), [3, 2]);
      expect(expanded.first.id, notice.id);
      expect(expanded.last.afterMessageId, channelMessages[1].id);
    },
  );
}

HermesRemoteEvent _event(int sequence) => HermesRemoteEvent(
  kind: HermesRemoteEventKind.message,
  channelId: 'one',
  eventId: 'event-$sequence',
  relayMessageId: 'message-$sequence',
  sequence: sequence,
  direction: HermesMessageDirection.inbound,
  text: 'Retained message $sequence',
  createdAt: DateTime.utc(2026, 10, 14, 12, 0, sequence),
);
