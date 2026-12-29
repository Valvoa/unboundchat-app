// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_event_projection.dart';

import 'test_database.dart';

/// Exercises Simple ingress and the decrypted E2E projection/paging boundary.
final class HermesConversationPreviewFixture {
  HermesConversationPreviewFixture({this.encrypted = false});
  final bool encrypted;
  final AppDatabase db = createTestDatabase();
  late final repository = DriftHermesMessengerRepository(
    db,
    now: () => DateTime.utc(2026, 10, 29),
  );
  late int conversationId;
  int sequence = 0;
  int _messageSequence = 0;
  static const channel = '11111111-1111-4111-8111-111111111111';
  static const gateway = 'gw-contract';

  Future<void> init() async {
    conversationId = (await repository.bindChannel(
      gatewayId: gateway,
      localDeviceId: channel,
      channelId: channel,
      displayName: 'Hermes preview',
    )).conversationId;
    if (encrypted) {
      await repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: gateway,
          registeredRecipientId: channel,
          registeredDeviceGeneration: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: channel,
            deviceGeneration: null,
          ),
        ),
      );
    }
  }

  Future<void> receive(String text, {bool edit = false}) async {
    sequence++;
    final eventId =
        '22222222-2222-4222-8222-${sequence.toString().padLeft(12, '0')}';
    if (!edit) _messageSequence = sequence;
    final messageId =
        '33333333-3333-4333-8333-${_messageSequence.toString().padLeft(12, '0')}';
    final createdAt = DateTime.utc(
      2026,
      10,
      30,
    ).add(Duration(seconds: sequence));
    if (encrypted) {
      final raw =
          (jsonDecode(
                    File(
                      'relay/test/fixtures/app-contract/v3-durable-event.json',
                    ).readAsStringSync(),
                  )
                  as Map<String, dynamic>)['sample']
              as Map<String, dynamic>;
      raw.addAll({
        'eventId': eventId,
        'messageId': messageId,
        'sequence': sequence,
        'type': edit ? 'message_edited' : 'message_created',
        'direction': 'hermes_to_app',
        'content': text,
        'createdAt': createdAt.millisecondsSinceEpoch,
        'conversationId': channel,
      });
      (raw['conversation'] as Map<String, dynamic>).addAll({
        'conversationId': channel,
        'threadId': null,
        'legacyChannelId': channel,
        'origin': 'legacy',
      });
      final saved = (await repository.loadGatewayRecovery(gateway))!;
      await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: saved.fence,
          requestedAfterCursor: saved.receiveCursor,
          nextCursor: sequence,
          events: [hermesE2eRemoteEvent(raw, gateway)],
        ),
      );
    } else {
      await repository.applyRemoteEventBatch(
        gatewayId: gateway,
        nextCursor: sequence,
        events: [
          HermesRemoteEvent(
            kind: edit
                ? HermesRemoteEventKind.edit
                : HermesRemoteEventKind.message,
            channelId: channel,
            eventId: eventId,
            relayMessageId: messageId,
            sequence: sequence,
            direction: HermesMessageDirection.inbound,
            text: text,
            createdAt: createdAt,
          ),
        ],
      );
    }
  }
}
