// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show OrderingTerm;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';

import '../../../helpers/hermes_runtime_fixture.dart';
import '../../../helpers/test_database.dart';

const _gateway = 'gw-vector';
const _answer = '44444444-4444-4444-8444-444444444444';

/// One relay clock reading shared by every part of the split answer. The
/// non-zero milliseconds also tie the whole-second local `created_at` column.
const _createdAtMs = 1788244496789;

/// Part ids as the connector assigns them: the first part keeps the answer id,
/// later parts append `:<part number>`.
String _partId(int part) => part == 1 ? _answer : '$_answer:$part';

/// Each part is a full-size relay content field (at most 10,000 UTF-16 units)
/// whose opening line names the part, so a reordered or merged transcript
/// cannot match by accident.
String _partText(int part) {
  final heading = '## Part $part of 4\n\n';
  return heading +
      List.filled(10000, '${part % 10}').join().substring(heading.length);
}

/// A relay v3 `message_created` event, parsed by the same DTO the live relay
/// page uses before it reaches the inbound store.
HermesRemoteEvent _part(int part) => HermesRelayEventDto.fromVersionedJson(
  {
    'eventId': '55555555-5555-4555-8555-${part.toString().padLeft(12, '0')}',
    'sequence': part,
    'createdAt': _createdAtMs,
    'type': 'message_created',
    'gatewayId': _gateway,
    'channelId': mailboxRoot,
    'conversationId': mailboxRoot,
    'messageId': _partId(part),
    'direction': 'hermes_to_app',
    'content': _partText(part),
    'metadata': {'version': 2, 'contentKind': 'text', 'textFormat': 'markdown'},
    'conversation': mailboxDescriptor(mailboxRoot),
  },
  protocolVersion: 3,
  effectiveCapabilities: hermesRelaySupportedCapabilities
      .map((capability) => capability.wireName)
      .toSet(),
).toRemoteEvent();

void main() {
  test('a split answer shows as separate messages in part order, '
      'whatever order its parts were stored in', () async {
    final db = createTestDatabase();
    final repository = DriftHermesMessengerRepository(db);
    addTearDown(() async {
      await repository.settleIconAssignments();
      await db.close();
    });
    final conversationId = (await repository.bindChannel(
      gatewayId: _gateway,
      localDeviceId: mailboxRoot,
      channelId: mailboxRoot,
      displayName: 'Agent chat',
    )).conversationId;

    Future<void> deliver(List<int> parts) => repository.applyRemoteEventBatch(
      gatewayId: _gateway,
      nextCursor: parts.last,
      events: [for (final part in parts) _part(part)],
    );

    // Store the parts as 3, 1, 4, 2 so local row ids disagree with part
    // order. A batch must ascend and may not move the cursor back, so parts
    // 1 and 2 arrive as historical replays carried with an already-stored
    // later part.
    await deliver([3]);
    await deliver([1, 4]);
    await deliver([2, 4]);

    final stored = await (db.select(
      db.messages,
    )..orderBy([(message) => OrderingTerm.asc(message.id)])).get();
    expect(
      stored.map((message) => message.content),
      [3, 1, 4, 2].map(_partText),
      reason: 'local row ids follow storage order, not part order',
    );

    // The transcript sorts by relay createdAt, then relay sequence, then local
    // id (hermesTranscriptOrder in hermes_store_projections.dart; the 1.5.238
    // release used the same sort). Identical createdAt leaves sequence to
    // decide, so part order wins over storage order.
    Future<void> expectPartOrder({int? limit, required List<int> parts}) async {
      final transcript = await repository
          .watchRichConversationMessages(conversationId, limit: limit)
          .first;
      expect(
        transcript.map((entry) => entry.relayBinding?.relayMessageId),
        parts.map(_partId),
      );
      expect(
        transcript.map((entry) => entry.message.content),
        parts.map(_partText),
      );
      for (final entry in transcript) {
        expect(entry.message.role, MessageRole.assistant);
        expect(entry.textFormat, HermesTextFormat.markdown);
        expect(entry.message.content.length, 10000);
      }
    }

    // Unbounded, and through the newest-first window the chat screen opens.
    await expectPartOrder(parts: [1, 2, 3, 4]);
    await expectPartOrder(limit: 3, parts: [2, 3, 4]);

    // A part id containing ':' is an opaque exact id: replaying part 2 finds
    // its stored row instead of adding a fifth message.
    await deliver([2, 4]);
    await expectPartOrder(parts: [1, 2, 3, 4]);
    final bindings = await db.select(db.hermesMessageBindings).get();
    expect(bindings.map((binding) => binding.relayMessageId).toSet(), {
      for (var part = 1; part <= 4; part++) _partId(part),
    });
    expect(bindings, hasLength(4));
    expect(await db.select(db.messages).get(), hasLength(4));
  });
}
