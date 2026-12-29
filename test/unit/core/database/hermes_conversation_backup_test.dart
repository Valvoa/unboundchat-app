// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';

void main() {
  test(
    'portable backup keeps list and mutation state; restored work stays quarantined',
    () async {
      const gateway = 'gw-backup';
      const root = '11111111-1111-4111-8111-111111111111';
      const epoch = '22222222-2222-4222-8222-222222222222';
      const remote = '33333333-3333-4333-8333-333333333333';
      final directory = await Directory(
        'build',
      ).createTemp('p1-conversation-backup-');
      addTearDown(() => directory.delete(recursive: true));
      final original = AppDatabase.forTesting(NativeDatabase.memory());
      final messenger = DriftHermesMessengerRepository(original);
      await messenger.bindChannel(
        gatewayId: gateway,
        localDeviceId: root,
        channelId: root,
        displayName: 'Backup',
      );
      await original.customStatement(
        'UPDATE hermes_gateway_accounts SET device_generation=?, availability=?',
        [epoch, 'available'],
      );
      messenger.setConversationAdmission(
        gateway,
        const HermesConversationGatewayAdmission(
          deviceGeneration: epoch,
          capabilityRevision: 1,
          rootChannelIds: [root],
        ),
      );
      await messenger.applyConversationSnapshot(
        HermesConversationSnapshot(
          gatewayId: gateway,
          deviceGeneration: epoch,
          capabilityRevision: 1,
          topologyRevision: 1,
          conversations: [
            HermesConversationSnapshotEntry(
              address: const HermesConversationAddress(
                gatewayId: gateway,
                rootChannelId: root,
                remoteConversationId: remote,
              ),
              threadId: remote,
              legacyChannelId: null,
              parentConversationId: null,
              title: 'Kept title',
              origin: HermesConversationOrigin.user,
              jobId: null,
              deleted: false,
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              revision: 1,
            ),
          ],
        ),
      );
      final binding =
          (await original.select(original.hermesChannelBindings).get()).last;
      final queued = await messenger.queueText(
        conversationId: binding.conversationId,
        text: 'Private saved text',
      );
      final mutation = (await messenger.renameConversation(
        binding.conversationId,
        title: 'Pending title',
      )).value!;
      await ConversationListProjection(
        original,
      ).setArchived(binding.conversationId, archived: true);
      final target = File('${directory.path}/portable.sqlite');
      await original.createConsistentSnapshot(target);
      await original.close();

      final restored = AppDatabase.forTesting(NativeDatabase(target));
      addTearDown(restored.close);
      final repository = DriftHermesMessengerRepository(restored);
      await repository.quarantineRestoredCandidate();
      final saved = await restored
          .select(restored.hermesConversationMutations)
          .getSingle();
      expect(saved.clientActionId, mutation.clientActionId);
      expect(saved.restoreQuarantined, isTrue);
      expect(
        (await restored.select(restored.hermesMessageBindings).getSingle())
            .clientMessageId,
        queued.clientMessageId,
      );
      expect(
        (await restored.select(restored.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.needsReview,
      );
      expect(
        (await ConversationListProjection(
          restored,
        ).watch(archived: true).first).single.title,
        'Kept title',
      );
      expect(await repository.pendingConversationMutations(gateway), isEmpty);
      expect(
        (await repository.claimEligibleOutboxAttempts(gateway)).attempts,
        isEmpty,
      );
    },
  );
}
