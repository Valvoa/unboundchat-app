// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';

import '../../../helpers/test_database.dart';

const _recipient = '11111111-1111-4111-8111-111111111111';
const _generation = '22222222-2222-4222-8222-222222222222';

HermesRemoteEvent _event(
  int sequence, {
  String channel = 'channel',
  String relay = 'relay',
  String? client = 'client',
  String? eventId,
  HermesRemoteEventKind kind = HermesRemoteEventKind.edit,
  HermesMessageDirection direction = HermesMessageDirection.inbound,
  HermesMediaEvent? media,
}) => HermesRemoteEvent(
  kind: kind,
  channelId: channel,
  eventId: eventId ?? 'event-$sequence',
  relayMessageId: relay,
  clientMessageId: client,
  sequence: sequence,
  direction: direction,
  text: 'private-canary',
  createdAt: DateTime.utc(2026),
  media: media,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final check in HermesRemoteEventCheck.values) {
    test(
      '${check.token} stays refused and only that event is quarantined',
      () async {
        final db = createTestDatabase();
        final repository = DriftHermesMessengerRepository(db);
        addTearDown(() async {
          await repository.settleIconAssignments();
          await db.close();
        });
        for (final channel in ['channel', 'other']) {
          await repository.bindChannel(
            gatewayId: 'gateway',
            localDeviceId: _recipient,
            channelId: channel,
            displayName: 'Agent',
          );
        }
        var saved = await repository.adoptRecipient(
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
        saved = await repository.persistNormalRealPage(
          HermesRecoveryRealPage(
            fence: saved.fence,
            requestedAfterCursor: 0,
            nextCursor: 1,
            events: [_event(1, kind: HermesRemoteEventKind.message)],
          ),
        );
        if (check == HermesRemoteEventCheck.direction) {
          await db
              .update(db.hermesMessageBindings)
              .write(
                const HermesMessageBindingsCompanion(
                  direction: Value(HermesMessageDirection.outbound),
                ),
              );
        }
        final bad = switch (check) {
          HermesRemoteEventCheck.channel => _event(
            2,
            channel: 'other',
            eventId: 'event-1',
          ),
          HermesRemoteEventCheck.author => _event(
            2,
            direction: HermesMessageDirection.outbound,
          ),
          HermesRemoteEventCheck.direction => _event(2),
          HermesRemoteEventCheck.relayId => _event(2, relay: 'different-relay'),
          HermesRemoteEventCheck.clientId => _event(
            2,
            client: 'different-client',
          ),
          HermesRemoteEventCheck.eventIdentity => _event(
            2,
            kind: HermesRemoteEventKind.message,
          ),
        };
        await expectLater(
          repository.applyRemoteEventBatch(
            gatewayId: 'gateway',
            nextCursor: 2,
            events: [bad],
          ),
          throwsA(
            isA<HermesMessengerException>()
                .having(
                  (e) => e.reason,
                  'reason',
                  HermesMessengerFailure.inconsistentRemoteEvent,
                )
                .having((e) => e.check, 'check', check),
          ),
        );
        final refused = <HermesRemoteEventCheck?>[];
        saved = await repository.persistNormalRealPage(
          HermesRecoveryRealPage(
            fence: saved.fence,
            requestedAfterCursor: 1,
            nextCursor: 3,
            events: [
              bad,
              _event(
                3,
                relay: 'new-message',
                client: null,
                kind: HermesRemoteEventKind.message,
              ),
            ],
          ),
          quarantine: (event, error) async {
            refused.add(error.check);
          },
        );
        expect(refused, [check]);
        expect(
          (
            saved.receiveCursor,
            saved.pendingAckCursor,
            saved.acknowledgedCursor,
          ),
          (3, 3, 0),
        );
        expect(await db.select(db.messages).get(), hasLength(2));
      },
    );
  }

  test('an old message whose chat details predate a legacy root repair still '
      'lands, as in 238', () async {
    final db = createTestDatabase();
    final repository = DriftHermesMessengerRepository(db);
    addTearDown(() async {
      await repository.settleIconAssignments();
      await db.close();
    });
    // An OpenClaw root chat: its id is the gateway's channel id.
    HermesConversationSnapshotEntry root({
      required bool legacy,
      required int revision,
    }) => HermesConversationSnapshotEntry(
      address: const HermesConversationAddress(
        gatewayId: 'gateway',
        rootChannelId: 'channel',
        remoteConversationId: 'channel',
      ),
      threadId: legacy ? null : 'channel',
      legacyChannelId: legacy ? 'channel' : null,
      parentConversationId: null,
      title: 'Agent',
      origin: legacy
          ? HermesConversationOrigin.legacy
          : HermesConversationOrigin.user,
      jobId: null,
      deleted: false,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026, 2),
      revision: revision,
    );
    await repository.bindChannel(
      gatewayId: 'gateway',
      localDeviceId: _recipient,
      channelId: 'channel',
      displayName: 'Agent',
    );
    final saved = await repository.adoptRecipient(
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
    repository.setConversationAdmission(
      'gateway',
      const HermesConversationGatewayAdmission(
        deviceGeneration: _generation,
        capabilityRevision: 1,
        rootChannelIds: ['channel'],
      ),
    );
    // The root as the connector's legacy-root repair leaves it: legacy again,
    // one revision newer than the thread details its old messages carry.
    final repaired = await repository.applyConversationSnapshot(
      HermesConversationSnapshot(
        gatewayId: 'gateway',
        deviceGeneration: _generation,
        capabilityRevision: 1,
        topologyRevision: 1,
        conversations: [root(legacy: true, revision: 2)],
      ),
      complete: false,
    );
    expect(repaired.outcome, HermesConversationOutcome.accepted);
    final before = await db.select(db.hermesChannelBindings).getSingle();
    expect(before.legacyChannelId, 'channel');
    expect(before.remoteRevision, 2);
    final refused = <HermesMessengerException>[];
    final after = await repository.persistNormalRealPage(
      HermesRecoveryRealPage(
        fence: saved.fence,
        requestedAfterCursor: 0,
        nextCursor: 1,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'channel',
            eventId: 'event-1',
            relayMessageId: 'relay',
            sequence: 1,
            direction: HermesMessageDirection.inbound,
            text: 'private-canary',
            createdAt: DateTime.utc(2026),
            conversation: root(legacy: false, revision: 1),
          ),
        ],
      ),
      quarantine: (event, error) async => refused.add(error),
    );
    expect(refused, isEmpty);
    expect(await db.select(db.messages).get(), hasLength(1));
    // The old details never overwrite the repaired route; only the message's
    // own bookkeeping (applied sequence, activity time) moves.
    final row = await db.select(db.hermesChannelBindings).getSingle();
    expect(
      row.copyWith(
        lastAppliedSequence: before.lastAppliedSequence,
        updatedAt: before.updatedAt,
      ),
      before,
    );
    expect(row.lastAppliedSequence, 1);
    expect((after.receiveCursor, after.pendingAckCursor), (1, 1));
  });

  test('an old message whose thread details still name a parent lands and '
      'leaves the newer unknown parent alone', () async {
    final db = createTestDatabase();
    final repository = DriftHermesMessengerRepository(db);
    addTearDown(() async {
      await repository.settleIconAssignments();
      await db.close();
    });
    // An agent thread: revision 1 names its root as parent, revision 2 (the
    // relay's first cron send) clears it.
    HermesConversationSnapshotEntry thread({
      required String? parent,
      required int revision,
    }) => HermesConversationSnapshotEntry(
      address: const HermesConversationAddress(
        gatewayId: 'gateway',
        rootChannelId: 'channel',
        remoteConversationId: 'thread',
      ),
      threadId: 'thread',
      legacyChannelId: null,
      parentConversationId: parent,
      title: 'Agent thread',
      origin: HermesConversationOrigin.agentThread,
      jobId: null,
      deleted: false,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026, 2),
      revision: revision,
    );
    await repository.bindChannel(
      gatewayId: 'gateway',
      localDeviceId: _recipient,
      channelId: 'channel',
      displayName: 'Agent',
    );
    final saved = await repository.adoptRecipient(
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
    repository.setConversationAdmission(
      'gateway',
      const HermesConversationGatewayAdmission(
        deviceGeneration: _generation,
        capabilityRevision: 1,
        rootChannelIds: ['channel'],
      ),
    );
    final created = await repository.applyConversationSnapshot(
      HermesConversationSnapshot(
        gatewayId: 'gateway',
        deviceGeneration: _generation,
        capabilityRevision: 1,
        topologyRevision: 1,
        conversations: [thread(parent: null, revision: 2)],
      ),
      complete: false,
    );
    expect(created.outcome, HermesConversationOutcome.accepted);
    // The row as saved before the parent bridge existed.
    await (db.update(
      db.hermesChannelBindings,
    )..where((t) => t.channelId.equals('thread'))).write(
      const HermesChannelBindingsCompanion(
        remoteParentKnown: Value(false),
        remoteParentChannelId: Value(null),
      ),
    );
    final refused = <HermesMessengerException>[];
    final after = await repository.persistNormalRealPage(
      HermesRecoveryRealPage(
        fence: saved.fence,
        requestedAfterCursor: 0,
        nextCursor: 1,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'thread',
            eventId: 'event-1',
            relayMessageId: 'relay',
            sequence: 1,
            direction: HermesMessageDirection.inbound,
            text: 'private-canary',
            createdAt: DateTime.utc(2026),
            conversation: thread(parent: 'channel', revision: 1),
          ),
        ],
      ),
      quarantine: (event, error) async => refused.add(error),
    );
    expect(refused, isEmpty);
    expect(await db.select(db.messages).get(), hasLength(1));
    final row = await (db.select(
      db.hermesChannelBindings,
    )..where((t) => t.channelId.equals('thread'))).getSingle();
    expect(row.remoteParentKnown, isFalse);
    expect(row.remoteParentChannelId, isNull);
    expect(row.remoteRevision, 2);
    expect((after.receiveCursor, after.pendingAckCursor), (1, 1));
  });

  test(
    'required media refusal blocks recovery without inventing ACK disposition',
    () async {
      final db = createTestDatabase();
      final repository = DriftHermesMessengerRepository(db);
      addTearDown(() async {
        await repository.settleIconAssignments();
        await db.close();
      });
      await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: _recipient,
        channelId: 'channel',
        displayName: 'Agent',
      );
      final initial = await repository.adoptRecipient(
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
      var refused = 0;
      final saved = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: initial.fence,
          requestedAfterCursor: 0,
          nextCursor: 3,
          events: [
            _event(1, kind: HermesRemoteEventKind.message),
            _event(
              2,
              direction: HermesMessageDirection.outbound,
              media: HermesMediaEvent(
                mediaId: _recipient,
                kind: HermesMediaKind.document,
                mimeType: 'text/plain',
                displayName: 'file.txt',
                size: 1,
                sha256: 'ab' * 32,
                deviceId: _recipient,
                deviceGeneration: _generation,
                capabilityRevision: 1,
                responsibility: HermesMediaResponsibility.mediaRequired,
              ),
            ),
            _event(
              3,
              relay: 'later',
              client: null,
              kind: HermesRemoteEventKind.message,
            ),
          ],
        ),
        quarantine: (event, error) async {
          refused++;
          expect(error.check, HermesRemoteEventCheck.author);
        },
      );
      expect(refused, 1);
      expect(saved.recoveryState, HermesRecoveryState.missingAckProof);
      expect(
        (saved.receiveCursor, saved.pendingAckCursor, saved.acknowledgedCursor),
        (0, null, 0),
      );
      expect(await db.select(db.messages).get(), hasLength(1));
      expect(await db.select(db.hermesMessageMedia).get(), isEmpty);
    },
  );

  test(
    'quarantine storage failure and sequence gaps never grant ACK evidence',
    () async {
      final db = createTestDatabase();
      final repository = DriftHermesMessengerRepository(db);
      addTearDown(() async {
        await repository.settleIconAssignments();
        await db.close();
      });
      await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: _recipient,
        channelId: 'channel',
        displayName: 'Agent',
      );
      final saved = await repository.adoptRecipient(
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
      var receipts = 0;
      Future<void> refuse(
        HermesRemoteEvent event,
        HermesMessengerException error,
      ) async {
        receipts++;
        throw StateError('storage_unavailable');
      }

      await expectLater(
        repository.persistNormalRealPage(
          HermesRecoveryRealPage(
            fence: saved.fence,
            requestedAfterCursor: 0,
            nextCursor: 2,
            events: [
              _event(1, kind: HermesRemoteEventKind.message),
              _event(2, direction: HermesMessageDirection.outbound),
            ],
          ),
          quarantine: refuse,
        ),
        throwsStateError,
      );
      expect(receipts, 1);
      expect(await db.select(db.messages).get(), isEmpty);
      final unchanged = (await repository.loadGatewayRecovery('gateway'))!;
      expect((unchanged.receiveCursor, unchanged.pendingAckCursor), (0, null));
      await expectLater(
        () => repository.persistNormalRealPage(
          HermesRecoveryRealPage(
            fence: saved.fence,
            requestedAfterCursor: 0,
            nextCursor: 2,
            events: [_event(2)],
          ),
          quarantine: refuse,
        ),
        throwsA(
          isA<HermesMessengerException>().having(
            (e) => e.reason,
            'reason',
            HermesMessengerFailure.unorderedBatch,
          ),
        ),
      );
      expect(receipts, 1);
    },
  );
}
