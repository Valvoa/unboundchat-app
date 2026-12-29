// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

void main() {
  test(
    'reply target and rich projection survive restart and retry paths',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'hermes_rich_restart_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final file = File('${tempDir.path}/hermes.sqlite');
      var nextClientId = 0;

      var db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(() => db.close());
      var repository = DriftHermesMessengerRepository(
        db,
        clientMessageIdGenerator: () => 'client-${++nextClientId}',
      );
      final channel = await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: 'device-1',
        channelId: 'channel-1',
        displayName: 'Helper',
      );
      await repository.applyTopologySnapshot(
        const HermesTopologySnapshot(
          localDeviceId: 'device-1',
          gateways: [
            HermesTopologyGateway(
              gatewayId: 'gateway-1',
              channels: [
                HermesTopologyChannel(
                  channelId: 'channel-1',
                  displayName: 'Helper',
                  archived: false,
                ),
              ],
            ),
          ],
        ),
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'channel-1',
            eventId: 'target-event',
            relayMessageId: 'target-relay',
            sequence: 1,
            direction: HermesMessageDirection.inbound,
            text: 'rich target',
            createdAt: DateTime.utc(2026, 9, 7),
            metadata: const HermesRichEventMetadata(
              version: 2,
              textFormat: HermesTextFormat.markdown,
              reactions: HermesMetadataField<List<HermesReaction>>.present([
                HermesReaction(actor: HermesReactionActor.hermes, emoji: '✅'),
              ]),
            ),
          ),
        ],
      );
      final target = await db.select(db.messages).getSingle();
      final reply = await repository.queueReply(
        conversationId: channel.conversationId,
        targetLocalMessageId: target.id,
        text: 'reply after restart',
      );
      await db.close();

      db = AppDatabase.forTesting(NativeDatabase(file));
      repository = DriftHermesMessengerRepository(
        db,
        clientMessageIdGenerator: () => 'client-${++nextClientId}',
      );
      final projected = await repository
          .watchRichConversationMessages(channel.conversationId)
          .first;
      final restoredTarget = projected.singleWhere(
        (message) => message.message.id == target.id,
      );
      expect(restoredTarget.textFormat, HermesTextFormat.markdown);
      expect(restoredTarget.reactions.single.emoji, '✅');
      expect(restoredTarget.relayBinding?.relayMessageId, 'target-relay');

      var claim = await repository.claimEligibleOutboxAttempts('gateway-1');
      expect(claim.attempts.single.replyToRelayMessageId, 'target-relay');
      await repository.finishOutboxAttempt(
        claim.attempts.single,
        const HermesOutboxOutcome.permanent(
          HermesOutboxReasonCode.remoteRejected,
        ),
      );
      await repository.retryMessage(reply.localMessageId);
      claim = await repository.claimEligibleOutboxAttempts('gateway-1');
      expect(claim.attempts.single.replyToRelayMessageId, 'target-relay');

      await (db.update(db.hermesOutboxItems)
            ..where((table) => table.id.equals(claim.attempts.single.outboxId)))
          .write(
            const HermesOutboxItemsCompanion(
              state: Value(HermesOutboxState.needsReview),
              reasonCode: Value(HermesOutboxReasonCode.retryWindowExpired),
            ),
          );
      final sentAgain = await repository.sendMessageAgainAsNew(
        reply.localMessageId,
      );
      expect(sentAgain.clientMessageId, isNot(reply.clientMessageId));
      final newBinding = (await db.select(db.hermesMessageBindings).get())
          .singleWhere((row) => row.localMessageId == sentAgain.localMessageId);
      final newRich =
          await (db.select(
                db.hermesMessageRichStates,
              )..where((table) => table.messageBindingId.equals(newBinding.id)))
              .getSingle();
      expect(newRich.replyToRelayMessageId, 'target-relay');

      final unavailableClaim = await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      );
      expect(
        unavailableClaim.attempts.single.clientMessageId,
        sentAgain.clientMessageId,
      );
      await repository.finishOutboxAttempt(
        unavailableClaim.attempts.single,
        const HermesOutboxOutcome.permanent(
          HermesOutboxReasonCode.replyTargetUnavailable,
        ),
      );
      final unavailableBeforeRestart =
          await (db.select(db.hermesOutboxItems)..where(
                (item) =>
                    item.id.equals(unavailableClaim.attempts.single.outboxId),
              ))
              .getSingle();
      await db.close();

      db = AppDatabase.forTesting(NativeDatabase(file));
      repository = DriftHermesMessengerRepository(
        db,
        clientMessageIdGenerator: () => 'client-${++nextClientId}',
      );
      final delivery = await repository
          .watchConversationDelivery(channel.conversationId)
          .first;
      expect(
        delivery.messages[sentAgain.localMessageId]?.reasonCode,
        HermesOutboxReasonCode.replyTargetUnavailable,
      );
      expect(delivery.messages[sentAgain.localMessageId]?.canRetry, isFalse);

      await expectLater(
        repository.retryMessage(sentAgain.localMessageId),
        throwsA(
          isA<HermesMessengerException>().having(
            (error) => error.reason,
            'reason',
            HermesMessengerFailure.replyTargetUnavailable,
          ),
        ),
      );
      final unavailableAfterRestart =
          await (db.select(db.hermesOutboxItems)..where(
                (item) =>
                    item.id.equals(unavailableClaim.attempts.single.outboxId),
              ))
              .getSingle();
      expect(unavailableAfterRestart.state, unavailableBeforeRestart.state);
      expect(
        unavailableAfterRestart.attemptFence,
        unavailableBeforeRestart.attemptFence,
      );
      expect(
        unavailableAfterRestart.reasonCode,
        HermesOutboxReasonCode.replyTargetUnavailable,
      );
      expect(
        (await (db.select(db.hermesMessageRichStates)..where(
                  (state) => state.messageBindingId.equals(newBinding.id),
                ))
                .getSingle())
            .replyToRelayMessageId,
        'target-relay',
      );
    },
  );
}
