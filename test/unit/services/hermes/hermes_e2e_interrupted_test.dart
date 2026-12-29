// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_event_projection.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_payload.dart';

import '../../../helpers/test_database.dart';

void main() {
  test('interruption clear removes only the exact current turn', () async {
    final store = HermesTransientStatusStore();
    addTearDown(store.dispose);
    final changes = <HermesTransientStatusEvent>[];
    final sub = store.events.listen(changes.add);
    addTearDown(sub.cancel);
    store.accept(
      HermesTransientStatusActive(
        gatewayId: 'gateway',
        channelId: 'chat',
        turnId: 'B',
        kind: HermesTransientStatusKind.working,
        expiresAt: DateTime.now().add(const Duration(seconds: 30)),
      ),
    );
    store.accept(
      const HermesTransientStatusClear(
        gatewayId: 'gateway',
        channelId: 'chat',
        turnId: 'A',
      ),
    );
    expect(changes.last, isA<HermesTransientStatusActive>());
    store.accept(
      const HermesTransientStatusClear(
        gatewayId: 'gateway',
        channelId: 'chat',
        turnId: 'B',
      ),
    );
    expect(changes.last, isA<HermesTransientStatusClear>());
  });

  Map<String, dynamic> event() => protocolMap(
    jsonDecode(
      File(
        'relay/test/fixtures/app-contract/v3-durable-event.json',
      ).readAsStringSync(),
    )['sample'],
  );

  for (final direction in ['hermes_to_app', 'app_to_hermes']) {
    test(
      'one final interrupted $direction edit keeps content and replay is inert',
      () async {
        final raw = event();
        raw['conversationId'] = raw['channelId'];
        raw['conversation']['conversationId'] = raw['channelId'];
        raw['conversation']['threadId'] = null;
        raw['conversation']['legacyChannelId'] = raw['channelId'];
        raw['conversation']['origin'] = 'legacy';
        final db = createTestDatabase();
        addTearDown(db.close);
        final repository = DriftHermesMessengerRepository(db);
        final gateway = raw['gatewayId'] as String;
        await repository.bindChannel(
          gatewayId: gateway,
          localDeviceId: 'device',
          channelId: raw['conversationId'] as String,
          displayName: 'Agent',
        );
        raw['direction'] = direction;
        raw['sequence'] = 1;
        raw['type'] = 'message_created';
        raw['content'] = 'A partial answer';
        await repository.applyRemoteEventBatch(
          gatewayId: gateway,
          nextCursor: 1,
          events: [hermesE2eRemoteEvent(raw, gateway)],
        );
        raw['sequence'] = 2;
        raw['type'] = 'message_edited';
        raw['eventId'] = '33333333-3333-4333-8333-333333333333';
        raw['metadata']['interrupted'] = true;
        final edit = hermesE2eRemoteEvent(raw, gateway);
        expect(edit.interrupted, isTrue);
        for (var replay = 0; replay < 2; replay++) {
          await repository.applyRemoteEventBatch(
            gatewayId: gateway,
            nextCursor: 2,
            events: [edit],
          );
          final rows = await db.select(db.messages).get();
          expect(rows, hasLength(1));
          expect(rows.single.content, 'A partial answer');
          expect(rows.single.status, MessageStatus.interrupted);
          expect(rows.single.requestMetadata, '{"hermesInterrupted":true}');
        }
      },
    );
  }

  test(
    'terminal outgoing edit retires an unechoed local outbox item',
    () async {
      final raw = event();
      raw['conversationId'] = raw['channelId'];
      raw['conversation']['conversationId'] = raw['channelId'];
      raw['conversation']['threadId'] = null;
      raw['conversation']['legacyChannelId'] = raw['channelId'];
      raw['conversation']['origin'] = 'legacy';
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(
        db,
        clientMessageIdGenerator: () => raw['messageId'] as String,
      );
      final gateway = raw['gatewayId'] as String;
      final channel = await repository.bindChannel(
        gatewayId: gateway,
        localDeviceId: 'device',
        channelId: raw['channelId'] as String,
        displayName: 'Agent',
      );
      final queued = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'An admitted request with no assistant row',
      );
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
      raw['sequence'] = 1;
      raw['type'] = 'message_edited';
      raw['direction'] = 'app_to_hermes';
      raw['content'] = 'An admitted request with no assistant row';
      raw['metadata']['interrupted'] = true;
      await repository.applyRemoteEventBatch(
        gatewayId: gateway,
        nextCursor: 1,
        events: [hermesE2eRemoteEvent(raw, gateway)],
      );
      final rows = await db.select(db.messages).get();
      expect(rows, hasLength(1));
      expect(rows.single.id, queued.localMessageId);
      expect(rows.single.status, MessageStatus.interrupted);
      expect(rows.single.requestMetadata, '{"hermesInterrupted":true}');
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  test('interrupted marker is true only and only a final edit', () {
    for (final invalid in [false, 'true', 1]) {
      final raw = event();
      raw['metadata']['interrupted'] = invalid;
      expect(
        () => validateHermesE2eEvent(raw, raw['gatewayId'] as String),
        throwsFormatException,
      );
    }
    final raw = event();
    raw['metadata']['interrupted'] = true;
    raw['type'] = 'message_created';
    expect(
      () => validateHermesE2eEvent(raw, raw['gatewayId'] as String),
      throwsFormatException,
    );
  });
}
