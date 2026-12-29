// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';

import '../../../helpers/test_database.dart';

const _recipientOne = '11111111-1111-4111-8111-111111111111';
const _recipientTwo = '22222222-2222-4222-8222-222222222222';
const _generationOne = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _generationTwo = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late DateTime now;

  setUp(() {
    db = createTestDatabase();
    now = DateTime.utc(2026, 9, 6, 12);
    repository = DriftHermesMessengerRepository(
      db,
      now: () => now,
      clientMessageIdGenerator: () => 'queued-client',
    );
  });

  tearDown(() => db.close());

  test('first v2 adoption resets unproved legacy receipt state', () async {
    await _bind(repository);
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 4,
      events: [_event(4, relayMessageId: 'legacy-relay')],
    );
    await repository.advanceAcknowledgedCursor(
      gatewayId: 'gateway-1',
      cursor: 3,
    );

    final adopted = await _adoptV2(repository);

    expect(adopted.recipientId, _recipientOne);
    expect(adopted.deviceGeneration, _generationOne);
    expect(adopted.receiveCursor, 0);
    expect(adopted.acknowledgedCursor, 0);
    expect(adopted.pendingAckCursor, isNull);
    expect(adopted.recoveryState, HermesRecoveryState.normal);
    expect(adopted.restoredAwaitingRecipient, isFalse);
    expect(await db.select(db.messages).get(), hasLength(1));
  });

  test(
    'adoption creates an absent row and rejects stale expectations',
    () async {
      final created = await repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'new-gateway',
          registeredRecipientId: _recipientOne,
          registeredDeviceGeneration: _generationOne,
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: null,
        ),
      );
      expect(created.receiveCursor, 0);

      await _expectFailure(
        repository.adoptRecipient(
          const HermesRecipientAdoption(
            gatewayId: 'new-gateway',
            registeredRecipientId: _recipientOne,
            registeredDeviceGeneration: _generationOne,
            protocol: HermesRecipientProtocol.version2,
            expectedStoredEpoch: null,
          ),
        ),
        HermesMessengerFailure.gatewayEpochMismatch,
      );
      await _expectFailure(
        repository.adoptRecipient(
          const HermesRecipientAdoption(
            gatewayId: 'new-gateway',
            registeredRecipientId: _recipientTwo,
            registeredDeviceGeneration: _generationTwo,
            protocol: HermesRecipientProtocol.version2,
            expectedStoredEpoch: HermesStoredRecipientEpoch(
              recipientId: _recipientTwo,
              deviceGeneration: _generationOne,
            ),
          ),
        ),
        HermesMessengerFailure.gatewayEpochMismatch,
      );
      expect(
        (await repository.loadGatewayRecovery('new-gateway'))!.recipientId,
        _recipientOne,
      );
    },
  );

  test(
    'same epoch clears only restore marker; new epoch resets receipts',
    () async {
      final binding = await _bind(repository);
      var snapshot = await _adoptV2(repository);
      snapshot = await repository.persistNormalRealPage(
        _realPage(snapshot, 0, 1),
      );
      await repository.queueText(
        conversationId: binding.conversationId,
        text: 'normal current outbox survives a new epoch',
      );
      snapshot = await repository.blockRecovery(
        snapshot.fence,
        state: HermesRecoveryState.cursorAhead,
      );
      await db
          .update(db.hermesGatewayAccounts)
          .write(
            const HermesGatewayAccountsCompanion(
              restoredAwaitingRecipient: Value(true),
            ),
          );

      final same = await repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'gateway-1',
          registeredRecipientId: _recipientOne,
          registeredDeviceGeneration: _generationOne,
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: _recipientOne,
            deviceGeneration: _generationOne,
          ),
        ),
      );
      expect(same.restoredAwaitingRecipient, isFalse);
      expect(same.recoveryState, HermesRecoveryState.cursorAhead);
      expect((same.receiveCursor, same.pendingAckCursor), (1, 1));

      final changed = await repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'gateway-1',
          registeredRecipientId: _recipientTwo,
          registeredDeviceGeneration: _generationTwo,
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: _recipientOne,
            deviceGeneration: _generationOne,
          ),
        ),
      );
      expect(changed.recipientId, _recipientTwo);
      expect(changed.deviceGeneration, _generationTwo);
      expect(changed.recoveryState, HermesRecoveryState.normal);
      expect((changed.receiveCursor, changed.acknowledgedCursor), (0, 0));
      expect(changed.pendingAckCursor, isNull);
      expect(await db.select(db.messages).get(), hasLength(2));
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.queued,
      );
    },
  );

  test(
    'v1 adoption is narrow and never clears proof it cannot validate',
    () async {
      final binding = await _bind(repository);
      await repository.queueText(
        conversationId: binding.conversationId,
        text: 'restored work stays quarantined',
      );
      await repository.quarantineRestoredCandidate();

      await _expectFailure(
        repository.adoptRecipient(
          const HermesRecipientAdoption(
            gatewayId: 'gateway-1',
            registeredRecipientId: _recipientOne,
            registeredDeviceGeneration: null,
            protocol: HermesRecipientProtocol.legacyV1,
            expectedStoredEpoch: HermesStoredRecipientEpoch(
              recipientId: _recipientOne,
              deviceGeneration: null,
            ),
          ),
        ),
        HermesMessengerFailure.recoveryBlocked,
      );

      final changed = await repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'gateway-1',
          registeredRecipientId: _recipientTwo,
          registeredDeviceGeneration: null,
          protocol: HermesRecipientProtocol.legacyV1,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: _recipientOne,
            deviceGeneration: null,
          ),
        ),
      );
      expect(changed.recipientId, _recipientTwo);
      expect(changed.restoredAwaitingRecipient, isFalse);
      final quarantined = await db.select(db.hermesOutboxItems).getSingle();
      expect(quarantined.state, HermesOutboxState.needsReview);
      expect(
        quarantined.reasonCode,
        HermesOutboxReasonCode.restoredDeliveryUnknown,
      );

      final v2 = await repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'gateway-1',
          registeredRecipientId: _recipientTwo,
          registeredDeviceGeneration: _generationOne,
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: _recipientTwo,
            deviceGeneration: null,
          ),
        ),
      );
      await _expectFailure(
        repository.adoptRecipient(
          const HermesRecipientAdoption(
            gatewayId: 'gateway-1',
            registeredRecipientId: _recipientOne,
            registeredDeviceGeneration: null,
            protocol: HermesRecipientProtocol.legacyV1,
            expectedStoredEpoch: HermesStoredRecipientEpoch(
              recipientId: _recipientTwo,
              deviceGeneration: _generationOne,
            ),
          ),
        ),
        HermesMessengerFailure.recoveryBlocked,
      );
      expect(v2.deviceGeneration, _generationOne);
    },
  );

  test('v1 cannot erase pending v2 proof on a legacy-shaped row', () async {
    await _bind(repository);
    await db
        .update(db.hermesGatewayAccounts)
        .write(
          const HermesGatewayAccountsCompanion(pendingAckCursor: Value(2)),
        );

    await _expectFailure(
      repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'gateway-1',
          registeredRecipientId: _recipientTwo,
          registeredDeviceGeneration: null,
          protocol: HermesRecipientProtocol.legacyV1,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: _recipientOne,
            deviceGeneration: null,
          ),
        ),
      ),
      HermesMessengerFailure.recoveryBlocked,
    );
    final gateway = await db.select(db.hermesGatewayAccounts).getSingle();
    expect(gateway.localDeviceId, _recipientOne);
    expect(gateway.pendingAckCursor, 2);
  });

  test('real pages, gaps, and exact ACK keep separate durable truth', () async {
    await _bind(repository);
    var snapshot = await _adoptV2(repository);
    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 0, 3),
    );
    expect((snapshot.receiveCursor, snapshot.pendingAckCursor), (3, 3));

    snapshot = await repository.confirmExactAcknowledgement(
      snapshot.fence,
      acknowledgedCursor: 2,
    );
    expect((snapshot.acknowledgedCursor, snapshot.pendingAckCursor), (2, 3));

    snapshot = await repository.persistNormalGap(
      HermesRecoveryGapPage(
        fence: snapshot.fence,
        fromExclusive: 3,
        throughCursor: 5,
      ),
    );
    expect((snapshot.receiveCursor, snapshot.acknowledgedCursor), (5, 2));
    expect(snapshot.pendingAckCursor, 3);
    expect(snapshot.historyGaps.single.fromExclusive, 3);

    snapshot = await repository.confirmExactAcknowledgement(
      snapshot.fence,
      acknowledgedCursor: 3,
    );
    expect((snapshot.acknowledgedCursor, snapshot.pendingAckCursor), (3, null));

    snapshot = await repository.persistNormalGap(
      HermesRecoveryGapPage(
        fence: snapshot.fence,
        fromExclusive: 5,
        throughCursor: 7,
      ),
    );
    expect(snapshot.historyGaps, hasLength(1));
    expect(
      (
        snapshot.historyGaps.single.fromExclusive,
        snapshot.historyGaps.single.throughCursor,
      ),
      (3, 7),
    );
    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 7, 8),
    );
    snapshot = await repository.confirmExactAcknowledgement(
      snapshot.fence,
      acknowledgedCursor: 8,
    );
    snapshot = await repository.persistNormalGap(
      HermesRecoveryGapPage(
        fence: snapshot.fence,
        fromExclusive: 8,
        throughCursor: 10,
      ),
    );
    expect(snapshot.historyGaps, hasLength(2));
  });

  test('recovery watcher sees gap-only insert, merge, and deletion', () async {
    await _bind(repository);
    await _adoptV2(repository);
    final gateway = await db.select(db.hermesGatewayAccounts).getSingle();
    final snapshots = <HermesGatewayRecoverySnapshot?>[];
    final subscription = repository
        .watchGatewayRecovery('gateway-1')
        .listen(snapshots.add);
    addTearDown(subscription.cancel);
    await _eventually(() => snapshots.isNotEmpty);
    expect(snapshots.last!.historyGaps, isEmpty);

    await db
        .into(db.hermesHistoryGaps)
        .insert(
          HermesHistoryGapsCompanion.insert(
            gatewayAccountId: gateway.id,
            recipientId: _recipientOne,
            deviceGeneration: _generationOne,
            fromExclusive: 1,
            throughCursor: 3,
          ),
        );
    await _eventually(() => snapshots.last!.historyGaps.length == 1);

    await db
        .into(db.hermesHistoryGaps)
        .insert(
          HermesHistoryGapsCompanion.insert(
            gatewayAccountId: gateway.id,
            recipientId: _recipientTwo,
            deviceGeneration: _generationTwo,
            fromExclusive: 6,
            throughCursor: 8,
          ),
        );
    await _eventually(() => snapshots.last!.historyGaps.length == 2);

    await db.transaction(() async {
      await db.delete(db.hermesHistoryGaps).go();
      await db
          .into(db.hermesHistoryGaps)
          .insert(
            HermesHistoryGapsCompanion.insert(
              gatewayAccountId: gateway.id,
              recipientId: _recipientOne,
              deviceGeneration: _generationOne,
              fromExclusive: 1,
              throughCursor: 8,
            ),
          );
    });
    await _eventually(
      () =>
          snapshots.last!.historyGaps.length == 1 &&
          snapshots.last!.historyGaps.single.throughCursor == 8,
    );

    await db.delete(db.hermesHistoryGaps).go();
    await _eventually(() => snapshots.last!.historyGaps.isEmpty);
  });

  test('repair gap rejects a saved-gap cursor as real proof', () async {
    await _bind(repository);
    var snapshot = await _adoptV2(repository);
    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 0, 10),
    );
    snapshot = await repository.confirmExactAcknowledgement(
      snapshot.fence,
      acknowledgedCursor: 3,
    );
    snapshot = await repository.persistRepairGap(
      HermesRecoveryGapPage(
        fence: snapshot.fence,
        fromExclusive: 3,
        throughCursor: 6,
      ),
      lastRealCursor: null,
    );

    await _expectFailure(
      repository.persistRepairGap(
        HermesRecoveryGapPage(
          fence: snapshot.fence,
          fromExclusive: 6,
          throughCursor: 10,
        ),
        lastRealCursor: 6,
      ),
      HermesMessengerFailure.invalidCursor,
    );

    final unchanged = await repository.loadGatewayRecovery('gateway-1');
    expect(
      (
        unchanged!.receiveCursor,
        unchanged.acknowledgedCursor,
        unchanged.pendingAckCursor,
      ),
      (10, 3, 10),
    );
    expect(unchanged.historyGaps, hasLength(1));
    expect(
      (
        unchanged.historyGaps.single.fromExclusive,
        unchanged.historyGaps.single.throughCursor,
      ),
      (3, 6),
    );
    expect(await db.select(db.messages).get(), hasLength(10));
  });

  test('exact ACK rejects a saved gap endpoint', () async {
    await _bind(repository);
    var snapshot = await _adoptV2(repository);
    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 0, 3),
    );
    snapshot = await repository.confirmExactAcknowledgement(
      snapshot.fence,
      acknowledgedCursor: 2,
    );
    snapshot = await repository.persistNormalGap(
      HermesRecoveryGapPage(
        fence: snapshot.fence,
        fromExclusive: 3,
        throughCursor: 5,
      ),
    );

    await _expectFailure(
      repository.confirmExactAcknowledgement(
        snapshot.fence,
        acknowledgedCursor: 5,
      ),
      HermesMessengerFailure.invalidCursor,
    );

    final unchanged = await repository.loadGatewayRecovery('gateway-1');
    expect(
      (
        unchanged!.receiveCursor,
        unchanged.acknowledgedCursor,
        unchanged.pendingAckCursor,
      ),
      (5, 2, 3),
    );
    expect(unchanged.historyGaps, hasLength(1));
    expect(await db.select(db.messages).get(), hasLength(3));
  });

  test('exact ACK below higher debt still rejects a gap cursor', () async {
    await _bind(repository);
    var snapshot = await _adoptV2(repository);
    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 0, 3),
    );
    snapshot = await repository.confirmExactAcknowledgement(
      snapshot.fence,
      acknowledgedCursor: 2,
    );
    snapshot = await repository.persistNormalGap(
      HermesRecoveryGapPage(
        fence: snapshot.fence,
        fromExclusive: 3,
        throughCursor: 5,
      ),
    );
    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 5, 7),
    );

    await _expectFailure(
      repository.confirmExactAcknowledgement(
        snapshot.fence,
        acknowledgedCursor: 4,
      ),
      HermesMessengerFailure.invalidCursor,
    );

    final unchanged = await repository.loadGatewayRecovery('gateway-1');
    expect(
      (
        unchanged!.receiveCursor,
        unchanged.acknowledgedCursor,
        unchanged.pendingAckCursor,
      ),
      (7, 2, 7),
    );
    expect(unchanged.historyGaps, hasLength(1));
    expect(await db.select(db.messages).get(), hasLength(5));
  });

  test('exact ACK above pending real debt is rejected', () async {
    await _bind(repository);
    var snapshot = await _adoptV2(repository);
    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 0, 5),
    );
    snapshot = await repository.confirmExactAcknowledgement(
      snapshot.fence,
      acknowledgedCursor: 2,
    );
    await db
        .update(db.hermesGatewayAccounts)
        .write(
          const HermesGatewayAccountsCompanion(pendingAckCursor: Value(3)),
        );
    snapshot = (await repository.loadGatewayRecovery('gateway-1'))!;

    await _expectFailure(
      repository.confirmExactAcknowledgement(
        snapshot.fence,
        acknowledgedCursor: 4,
      ),
      HermesMessengerFailure.invalidCursor,
    );

    final unchanged = await repository.loadGatewayRecovery('gateway-1');
    expect(
      (
        unchanged!.receiveCursor,
        unchanged.acknowledgedCursor,
        unchanged.pendingAckCursor,
      ),
      (5, 2, 3),
    );
    expect(unchanged.historyGaps, isEmpty);
    expect(await db.select(db.messages).get(), hasLength(5));
  });

  test('repair real page rejects a saved gap before mutation', () async {
    await _bind(repository);
    var snapshot = await _adoptV2(repository);
    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 0, 3),
    );
    snapshot = await repository.confirmExactAcknowledgement(
      snapshot.fence,
      acknowledgedCursor: 2,
    );
    snapshot = await repository.persistNormalGap(
      HermesRecoveryGapPage(
        fence: snapshot.fence,
        fromExclusive: 3,
        throughCursor: 5,
      ),
    );
    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 5, 6),
    );

    await _expectFailure(
      repository.persistRepairRealPage(_realPage(snapshot, 3, 4)),
      HermesMessengerFailure.invalidCursor,
    );

    final unchanged = await repository.loadGatewayRecovery('gateway-1');
    expect(
      (
        unchanged!.receiveCursor,
        unchanged.acknowledgedCursor,
        unchanged.pendingAckCursor,
      ),
      (6, 2, 6),
    );
    expect(unchanged.historyGaps, hasLength(1));
    expect(await db.select(db.messages).get(), hasLength(4));
  });

  test('normal real page rejects a saved same-epoch gap', () async {
    await _bind(repository);
    final snapshot = await _adoptV2(repository);
    final gateway = await db.select(db.hermesGatewayAccounts).getSingle();
    await db
        .into(db.hermesHistoryGaps)
        .insert(
          HermesHistoryGapsCompanion.insert(
            gatewayAccountId: gateway.id,
            recipientId: _recipientOne,
            deviceGeneration: _generationOne,
            fromExclusive: 0,
            throughCursor: 1,
          ),
        );

    await _expectFailure(
      repository.persistNormalRealPage(_realPage(snapshot, 0, 1)),
      HermesMessengerFailure.invalidCursor,
    );

    final unchanged = await repository.loadGatewayRecovery('gateway-1');
    expect(
      (
        unchanged!.receiveCursor,
        unchanged.acknowledgedCursor,
        unchanged.pendingAckCursor,
      ),
      (0, 0, null),
    );
    expect(unchanged.historyGaps, hasLength(1));
    expect(await db.select(db.messages).get(), isEmpty);
  });

  test('nonintersecting real pages and lower real ACK remain valid', () async {
    await _bind(repository);
    var snapshot = await _adoptV2(repository);
    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 0, 3),
    );
    snapshot = await repository.confirmExactAcknowledgement(
      snapshot.fence,
      acknowledgedCursor: 2,
    );
    snapshot = await repository.persistNormalGap(
      HermesRecoveryGapPage(
        fence: snapshot.fence,
        fromExclusive: 3,
        throughCursor: 5,
      ),
    );
    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 5, 7),
    );

    snapshot = await repository.persistRepairRealPage(
      _realPage(snapshot, 2, 3),
    );
    snapshot = await repository.confirmExactAcknowledgement(
      snapshot.fence,
      acknowledgedCursor: 3,
    );
    snapshot = await repository.confirmExactAcknowledgement(
      snapshot.fence,
      acknowledgedCursor: 3,
    );

    expect(
      (
        snapshot.receiveCursor,
        snapshot.acknowledgedCursor,
        snapshot.pendingAckCursor,
      ),
      (7, 3, 7),
    );
    expect(snapshot.historyGaps, hasLength(1));
    expect(await db.select(db.messages).get(), hasLength(5));
  });

  test(
    'repair accepts an exact limited replay and settles its ACK debt',
    () async {
      await _bind(repository);
      var snapshot = await _adoptV2(repository);
      final full = 'full-'.padRight(9000, 'x');
      final original = _event(
        1,
        text: full,
        eventId: 'same-long-event',
        relayMessageId: 'same-long-message',
      );
      snapshot = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: snapshot.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [original],
        ),
      );
      final before = await db.select(db.messages).getSingle();
      expect(snapshot.pendingAckCursor, 1);

      for (final replay in [
        _event(
          1,
          text: '$hermesLimitedCopyMarker${'wrong'.padRight(4072, 'y')}',
          eventId: original.eventId,
          relayMessageId: original.relayMessageId,
          createdAt: original.createdAt,
        ),
        _event(
          1,
          text: hermesLimitedTextProjection(full),
          eventId: 'foreign-event',
          relayMessageId: original.relayMessageId,
          createdAt: original.createdAt,
        ),
        _event(
          1,
          text: hermesLimitedTextProjection(full),
          eventId: original.eventId,
          relayMessageId: 'foreign-message',
          createdAt: original.createdAt,
        ),
      ]) {
        await _expectFailure(
          repository.persistRepairRealPage(
            HermesRecoveryRealPage(
              fence: snapshot.fence,
              requestedAfterCursor: 0,
              nextCursor: 1,
              events: [replay],
            ),
          ),
          HermesMessengerFailure.inconsistentRemoteEvent,
        );
      }
      expect((await db.select(db.messages).getSingle()).content, full);
      expect(
        (await repository.loadGatewayRecovery('gateway-1'))!.pendingAckCursor,
        1,
      );

      snapshot = await repository.persistRepairRealPage(
        HermesRecoveryRealPage(
          fence: snapshot.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [
            _event(
              1,
              text: hermesLimitedTextProjection(full),
              eventId: original.eventId,
              relayMessageId: original.relayMessageId,
              createdAt: original.createdAt,
            ),
          ],
        ),
      );

      final after = await db.select(db.messages).getSingle();
      expect(after.id, before.id);
      expect(after.content, full);
      expect(snapshot.pendingAckCursor, 1);

      snapshot = await repository.confirmExactAcknowledgement(
        snapshot.fence,
        acknowledgedCursor: 1,
      );
      expect(snapshot.acknowledgedCursor, 1);
      expect(snapshot.pendingAckCursor, isNull);
    },
  );

  test('old-generation gap does not block new-generation real page', () async {
    await _bind(repository);
    var snapshot = await _adoptV2(repository);
    snapshot = await repository.persistNormalGap(
      HermesRecoveryGapPage(
        fence: snapshot.fence,
        fromExclusive: 0,
        throughCursor: 2,
      ),
    );
    snapshot = await repository.adoptRecipient(
      const HermesRecipientAdoption(
        gatewayId: 'gateway-1',
        registeredRecipientId: _recipientOne,
        registeredDeviceGeneration: _generationTwo,
        protocol: HermesRecipientProtocol.version2,
        expectedStoredEpoch: HermesStoredRecipientEpoch(
          recipientId: _recipientOne,
          deviceGeneration: _generationOne,
        ),
      ),
    );

    snapshot = await repository.persistNormalRealPage(
      _realPage(snapshot, 0, 2),
    );

    expect((snapshot.receiveCursor, snapshot.pendingAckCursor), (2, 2));
    expect(snapshot.historyGaps, hasLength(1));
    expect(snapshot.historyGaps.single.deviceGeneration, _generationOne);
    expect(await db.select(db.messages).get(), hasLength(2));
  });

  test(
    'repair keeps higher debt until a gap replaces it with real proof',
    () async {
      await _bind(repository);
      var snapshot = await _adoptV2(repository);
      snapshot = await repository.persistNormalRealPage(
        _realPage(snapshot, 0, 10),
      );
      snapshot = await repository.confirmExactAcknowledgement(
        snapshot.fence,
        acknowledgedCursor: 3,
      );

      snapshot = await repository.persistRepairRealPage(
        _realPage(snapshot, 3, 6),
      );
      expect((snapshot.receiveCursor, snapshot.pendingAckCursor), (10, 10));
      expect(snapshot.acknowledgedCursor, 3);

      final staleFence = snapshot.fence;
      snapshot = await repository.persistRepairGap(
        HermesRecoveryGapPage(
          fence: snapshot.fence,
          fromExclusive: 6,
          throughCursor: 10,
        ),
        lastRealCursor: 6,
      );
      expect((snapshot.receiveCursor, snapshot.pendingAckCursor), (10, 6));
      expect(snapshot.acknowledgedCursor, 3);
      await _expectFailure(
        repository.confirmExactAcknowledgement(
          staleFence,
          acknowledgedCursor: 10,
        ),
        HermesMessengerFailure.gatewayEpochMismatch,
      );

      snapshot = await repository.confirmExactAcknowledgement(
        snapshot.fence,
        acknowledgedCursor: 6,
      );
      expect(
        (snapshot.acknowledgedCursor, snapshot.pendingAckCursor),
        (6, null),
      );
    },
  );

  test(
    'noncovering repair gap and missing-proof block preserve debt',
    () async {
      await _bind(repository);
      var snapshot = await _adoptV2(repository);
      snapshot = await repository.persistNormalRealPage(
        _realPage(snapshot, 0, 6),
      );
      snapshot = await repository.persistRepairGap(
        HermesRecoveryGapPage(
          fence: snapshot.fence,
          fromExclusive: 0,
          throughCursor: 3,
        ),
        lastRealCursor: null,
      );
      expect((snapshot.receiveCursor, snapshot.pendingAckCursor), (6, 6));

      snapshot = await repository.blockRecovery(
        snapshot.fence,
        state: HermesRecoveryState.missingAckProof,
      );
      expect(snapshot.recoveryState, HermesRecoveryState.missingAckProof);
      expect((snapshot.receiveCursor, snapshot.pendingAckCursor), (6, 6));
    },
  );

  test(
    'repair gap clears covered debt when its last real point is already ACKed',
    () async {
      await _bind(repository);
      var snapshot = await _adoptV2(repository);
      snapshot = await repository.persistNormalRealPage(
        _realPage(snapshot, 0, 6),
      );
      snapshot = await repository.confirmExactAcknowledgement(
        snapshot.fence,
        acknowledgedCursor: 3,
      );

      snapshot = await repository.persistRepairGap(
        HermesRecoveryGapPage(
          fence: snapshot.fence,
          fromExclusive: 3,
          throughCursor: 6,
        ),
        lastRealCursor: 3,
      );

      expect(
        (snapshot.acknowledgedCursor, snapshot.pendingAckCursor),
        (3, null),
      );
    },
  );

  test(
    'rescan preserves a newer edit and inserts a novel older message once',
    () async {
      final binding = await _bind(repository);
      final firstAt = DateTime.utc(2026, 9, 1, 10);
      final secondAt = DateTime.utc(2026, 9, 1, 11);
      final editedAt = DateTime.utc(2026, 9, 1, 12);
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          _event(
            1,
            text: 'old text',
            eventId: 'first-create',
            relayMessageId: 'first-relay',
            createdAt: firstAt,
          ),
        ],
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 3,
        events: [
          _event(
            3,
            text: 'newest edit',
            kind: HermesRemoteEventKind.edit,
            eventId: 'first-edit',
            relayMessageId: 'first-relay',
            createdAt: editedAt,
          ),
        ],
      );
      await repository.markConversationRead(
        binding.conversationId,
        readThrough: editedAt,
      );
      var snapshot = await _adoptV2(repository);

      snapshot = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: snapshot.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [
            _event(
              1,
              text: 'old text',
              eventId: 'first-create',
              relayMessageId: 'first-relay',
              createdAt: firstAt,
            ),
          ],
        ),
      );
      snapshot = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: snapshot.fence,
          requestedAfterCursor: 1,
          nextCursor: 2,
          events: [
            _event(
              2,
              text: 'missing older message',
              eventId: 'second-create',
              relayMessageId: 'second-relay',
              createdAt: secondAt,
            ),
          ],
        ),
      );
      snapshot = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: snapshot.fence,
          requestedAfterCursor: 2,
          nextCursor: 3,
          events: [
            _event(
              3,
              text: 'newest edit',
              kind: HermesRemoteEventKind.edit,
              eventId: 'first-edit',
              relayMessageId: 'first-relay',
              createdAt: editedAt,
            ),
          ],
        ),
      );
      snapshot = await repository.persistRepairRealPage(
        HermesRecoveryRealPage(
          fence: snapshot.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [
            _event(
              1,
              text: 'old text',
              eventId: 'first-create',
              relayMessageId: 'first-relay',
              createdAt: firstAt,
            ),
          ],
        ),
      );

      final messages = await (db.select(
        db.messages,
      )..orderBy([(table) => OrderingTerm.asc(table.createdAt)])).get();
      expect(messages, hasLength(2));
      expect(messages.map((message) => message.content), [
        'newest edit',
        'missing older message',
      ]);
      final bindings = await (db.select(
        db.hermesMessageBindings,
      )..orderBy([(table) => OrderingTerm.asc(table.sequence)])).get();
      expect(bindings.map((row) => row.sequence), [2, 3]);
      expect(bindings.last.relayCreatedAtMs, firstAt.millisecondsSinceEpoch);
      final conversation = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(binding.conversationId))).getSingle();
      expect(conversation.updatedAt.toUtc(), now);
      expect(conversation.lastReadAt?.toUtc(), editedAt);

      await _expectFailure(
        repository.persistRepairRealPage(
          HermesRecoveryRealPage(
            fence: snapshot.fence,
            requestedAfterCursor: 0,
            nextCursor: 1,
            events: [
              _event(
                1,
                text: 'old text',
                eventId: 'first-create',
                relayMessageId: 'first-relay',
                direction: HermesMessageDirection.outbound,
                createdAt: firstAt,
              ),
            ],
          ),
        ),
        HermesMessengerFailure.inconsistentRemoteEvent,
      );
    },
  );

  test(
    'recovery replay never recreates a deleted local conversation',
    () async {
      final binding = await _bind(repository);
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [_event(1)],
      );
      await (db.update(db.conversations)
            ..where((table) => table.id.equals(binding.conversationId)))
          .write(const ConversationsCompanion(isDeleted: Value(true)));
      var snapshot = await _adoptV2(repository);

      snapshot = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: snapshot.fence,
          requestedAfterCursor: 0,
          nextCursor: 2,
          events: [
            _event(1),
            _event(
              2,
              eventId: 'novel-deleted-event',
              relayMessageId: 'novel-deleted-message',
            ),
          ],
        ),
      );

      final conversation = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(binding.conversationId))).getSingle();
      expect(conversation.isDeleted, isTrue);
      expect(await db.select(db.messages).get(), hasLength(1));
      expect(snapshot.receiveCursor, 2);
    },
  );

  test('restore and recovery blocks stop queue and automatic claims', () async {
    final binding = await _bind(repository);
    var snapshot = await _adoptV2(repository);
    await repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: _recipientOne,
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
    final queued = await repository.queueText(
      conversationId: binding.conversationId,
      text: 'do not send while proof is blocked',
    );
    snapshot = await repository.blockRecovery(
      snapshot.fence,
      state: HermesRecoveryState.cursorAhead,
    );
    final delivery = await repository
        .watchConversationDelivery(binding.conversationId)
        .first;
    expect(delivery.recoveryReady, isFalse);
    expect(delivery.canQueue, isFalse);
    expect(
      (await repository.claimEligibleOutboxAttempts('gateway-1')).attempts,
      isEmpty,
    );
    await _expectFailure(
      repository.queueText(
        conversationId: binding.conversationId,
        text: 'blocked',
      ),
      HermesMessengerFailure.recoveryBlocked,
    );
    await repository.cancelMessage(queued.localMessageId);

    await repository.quarantineRestoredCandidate();
    final row = await db.select(db.hermesOutboxItems).getSingle();
    expect(row.state, HermesOutboxState.needsReview);
    expect(row.reasonCode, HermesOutboxReasonCode.restoredDeliveryUnknown);
    expect(row.attemptFence, 2);
    final restoredSnapshot = await repository.loadGatewayRecovery('gateway-1');
    expect(restoredSnapshot!.recoveryState, HermesRecoveryState.cursorAhead);
    expect(restoredSnapshot.restoredAwaitingRecipient, isTrue);
  });

  test(
    'retry projection and action both stop while recovery is blocked',
    () async {
      final binding = await _bind(repository);
      var snapshot = await _adoptV2(repository);
      final queued = await repository.queueText(
        conversationId: binding.conversationId,
        text: 'retry only after recovery is ready',
      );
      await db
          .update(db.hermesOutboxItems)
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.failed),
              attemptFence: const Value(1),
              firstAttemptAt: Value(now),
              lastAttemptAt: Value(now),
              reasonCode: const Value(HermesOutboxReasonCode.remoteRejected),
            ),
          );
      snapshot = await repository.blockRecovery(
        snapshot.fence,
        state: HermesRecoveryState.missingAckProof,
      );

      final delivery = await repository
          .watchConversationDelivery(binding.conversationId)
          .first;
      expect(delivery.messages[queued.localMessageId]!.canRetry, isFalse);
      await _expectFailure(
        repository.retryMessage(queued.localMessageId),
        HermesMessengerFailure.recoveryBlocked,
      );
      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect((item.state, item.attemptFence), (HermesOutboxState.failed, 1));
    },
  );

  test('UUIDs and safe cursor bounds fail before any mutation', () async {
    await _expectFailure(
      Future.sync(
        () => repository.adoptRecipient(
          const HermesRecipientAdoption(
            gatewayId: 'gateway-1',
            registeredRecipientId: 'NOT-A-UUID',
            registeredDeviceGeneration: _generationOne,
            protocol: HermesRecipientProtocol.version2,
            expectedStoredEpoch: null,
          ),
        ),
      ),
      HermesMessengerFailure.invalidId,
    );
    expect(await db.select(db.hermesGatewayAccounts).get(), isEmpty);

    await _bind(repository);
    final snapshot = await _adoptV2(repository);
    await _expectFailure(
      Future.sync(
        () => repository.persistNormalGap(
          HermesRecoveryGapPage(
            fence: snapshot.fence,
            fromExclusive: 0,
            throughCursor: hermesMaximumRecoveryCursor + 1,
          ),
        ),
      ),
      HermesMessengerFailure.invalidCursor,
    );
    expect(
      (await repository.loadGatewayRecovery('gateway-1'))!.receiveCursor,
      0,
    );
  });
}

Future<HermesConversationBinding> _bind(
  DriftHermesMessengerRepository repository,
) {
  return repository.bindChannel(
    gatewayId: 'gateway-1',
    localDeviceId: _recipientOne,
    channelId: 'channel-1',
    displayName: 'Helper',
  );
}

Future<HermesGatewayRecoverySnapshot> _adoptV2(
  DriftHermesMessengerRepository repository,
) {
  return repository.adoptRecipient(
    const HermesRecipientAdoption(
      gatewayId: 'gateway-1',
      registeredRecipientId: _recipientOne,
      registeredDeviceGeneration: _generationOne,
      protocol: HermesRecipientProtocol.version2,
      expectedStoredEpoch: HermesStoredRecipientEpoch(
        recipientId: _recipientOne,
        deviceGeneration: null,
      ),
    ),
  );
}

HermesRecoveryRealPage _realPage(
  HermesGatewayRecoverySnapshot snapshot,
  int after,
  int through,
) {
  return HermesRecoveryRealPage(
    fence: snapshot.fence,
    requestedAfterCursor: after,
    nextCursor: through,
    events: [
      for (var sequence = after + 1; sequence <= through; sequence++)
        _event(sequence),
    ],
  );
}

HermesRemoteEvent _event(
  int sequence, {
  String text = 'remote text',
  HermesRemoteEventKind kind = HermesRemoteEventKind.message,
  String? eventId,
  String? relayMessageId,
  HermesMessageDirection direction = HermesMessageDirection.inbound,
  DateTime? createdAt,
}) {
  return HermesRemoteEvent(
    kind: kind,
    channelId: 'channel-1',
    eventId: eventId ?? 'event-$sequence',
    relayMessageId: relayMessageId ?? 'relay-$sequence',
    sequence: sequence,
    direction: direction,
    text: text,
    createdAt: createdAt ?? DateTime.utc(2026, 9, 1, 0, 0, sequence),
  );
}

Future<void> _expectFailure<T>(
  Future<T> future,
  HermesMessengerFailure failure,
) {
  return expectLater(
    future,
    throwsA(
      isA<HermesMessengerException>().having(
        (error) => error.reason,
        'reason',
        failure,
      ),
    ),
  );
}

Future<void> _eventually(bool Function() condition) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('condition did not become true');
}
