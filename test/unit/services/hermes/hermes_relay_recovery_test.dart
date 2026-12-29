// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/test_database.dart';

const _device = '11111111-1111-4111-8111-111111111111';
const _oldDevice = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _generationOne = '22222222-2222-4222-8222-222222222222';
const _generationTwo = '33333333-3333-4333-8333-333333333333';

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late SyncIdentityGuard guard;

  setUp(() {
    db = createTestDatabase();
    repository = DriftHermesMessengerRepository(db);
    guard = SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated('account-one'),
      currentSupabaseUserId: () => 'account-one',
    );
  });

  tearDown(() => db.close());

  test(
    'first v2 adoption rescans from zero before socket push and send',
    () async {
      await _bind(repository, deviceId: _device);
      final originalEvents = [
        _remoteEvent(1, text: 'old copy', messageId: 'message-1'),
        _remoteEvent(
          2,
          kind: HermesRemoteEventKind.edit,
          text: 'new copy',
          messageId: 'message-1',
        ),
      ];
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: originalEvents,
      );
      await repository.advanceAcknowledgedCursor(
        gatewayId: 'gateway-1',
        cursor: 2,
      );
      final localId = (await db.select(db.messages).getSingle()).id;
      final relay = _RecoveryRelay()
        ..pageResults.add(
          _eventsPage(
            generation: _generationOne,
            after: 0,
            events: [
              _eventJson(1, text: 'old copy', messageId: 'message-1'),
              _eventJson(
                2,
                type: 'message_edited',
                text: 'new copy',
                messageId: 'message-1',
              ),
            ],
          ),
        );
      final push = _RecoveryPushSource();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _device, pushTokenSource: push);
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      await repository.queueText(
        conversationId: channel.conversationId,
        text: 'send only after recovery',
      );
      await session.waitForIdle();

      final snapshot = await repository.loadGatewayRecovery('gateway-1');
      expect(snapshot!.deviceGeneration, _generationOne);
      expect(
        (
          snapshot.receiveCursor,
          snapshot.acknowledgedCursor,
          snapshot.pendingAckCursor,
        ),
        (2, 2, null),
      );
      final message = (await db.select(db.messages).get()).singleWhere(
        (row) => row.id == localId,
      );
      expect(message.id, localId);
      expect(message.content, 'new copy');
      expect(
        relay.operations.indexOf('page-v2-0'),
        lessThan(relay.operations.indexOf('open-live')),
      );
      expect(
        relay.operations.indexOf('ack-v2-2'),
        lessThan(relay.operations.indexOf('open-live')),
      );
      expect(
        relay.operations.indexOf('open-live'),
        lessThan(relay.operations.indexOf('push-put')),
      );
      expect(
        relay.operations.indexOf('open-live'),
        lessThan(relay.operations.indexOf('submit-v2')),
      );
      expect(relay.discoveryMaximumVersion, 3);
      expect(relay.discoveryCapabilities, hermesRelaySupportedCapabilities);
      expect(relay.usedProtocols, isNotEmpty);
      expect(
        relay.usedProtocols.every(
          (descriptor) => identical(descriptor, relay.descriptor),
        ),
        isTrue,
      );
    },
  );

  test(
    'changed generation resets receipts and replays one local copy',
    () async {
      await _bind(repository, deviceId: _device);
      var snapshot = await _adopt(
        repository,
        gatewayId: 'gateway-1',
        deviceId: _device,
        generation: _generationOne,
      );
      snapshot = await repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: snapshot.fence,
          requestedAfterCursor: 0,
          nextCursor: 1,
          events: [_remoteEvent(1, text: 'kept once')],
        ),
      );
      await repository.confirmExactAcknowledgement(
        snapshot.fence,
        acknowledgedCursor: 1,
      );
      final localId = (await db.select(db.messages).getSingle()).id;
      final relay = _RecoveryRelay()
        ..generationByGateway['gateway-1'] = _generationTwo
        ..pageResults.add(
          _eventsPage(
            generation: _generationTwo,
            after: 0,
            events: [_eventJson(1, text: 'kept once')],
          ),
        );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _device);

      final recovered = await repository.loadGatewayRecovery('gateway-1');
      expect(recovered!.deviceGeneration, _generationTwo);
      expect((recovered.receiveCursor, recovered.acknowledgedCursor), (1, 1));
      final messages = await db.select(db.messages).get();
      expect(messages, hasLength(1));
      expect(messages.single.id, localId);
      expect(relay.operations, contains('page-v2-0'));
    },
  );

  test(
    'normal gaps advance receive state but only real pages are ACKed',
    () async {
      final relay = _RecoveryRelay()
        ..pageResults.addAll([
          _gapPage(generation: _generationOne, after: 0, through: 2),
          _eventsPage(
            generation: _generationOne,
            after: 2,
            events: [_eventJson(3, text: 'first retained real event')],
          ),
        ]);
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _device);

      final snapshot = await repository.loadGatewayRecovery('gateway-1');
      expect(
        (
          snapshot!.receiveCursor,
          snapshot.acknowledgedCursor,
          snapshot.pendingAckCursor,
        ),
        (3, 3, null),
      );
      expect(
        snapshot.historyGaps.map(
          (gap) => (gap.fromExclusive, gap.throughCursor),
        ),
        [(0, 2)],
      );
      expect(relay.acknowledgedCursors, [3]);
      expect(relay.operations, isNot(contains('ack-v2-2')));
    },
  );

  test(
    'two repair gaps remove pruned debt without ACKing a gap cursor',
    () async {
      await _seedPending(repository, through: 4);
      var authorizationDepartures = 0;
      final relay = _RecoveryRelay()
        ..ackErrors.add(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 403,
            code: HermesRelayErrorCode.ackEventNotOwned,
          ),
        )
        ..pageResults.addAll([
          _gapPage(generation: _generationOne, after: 0, through: 2),
          _gapPage(generation: _generationOne, after: 2, through: 4),
        ]);
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        onAuthorizationRejected: () => authorizationDepartures++,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _device);

      final snapshot = await repository.loadGatewayRecovery('gateway-1');
      expect(snapshot!.pendingAckCursor, equals(null));
      expect(snapshot.acknowledgedCursor, 0);
      expect(snapshot.receiveCursor, 4);
      expect(snapshot.recoveryState, HermesRecoveryState.normal);
      expect(relay.acknowledgedCursors, [4]);
      expect(authorizationDepartures, 0);
      expect(relay.sockets, hasLength(1));
    },
  );

  test(
    'repair keeps higher debt until a real lower endpoint replaces it',
    () async {
      await _seedPending(repository, through: 4);
      final relay = _RecoveryRelay()
        ..ackErrors.add(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            code: HermesRelayErrorCode.invalidAckCursor,
          ),
        )
        ..pageResults.addAll([
          _eventsPage(
            generation: _generationOne,
            after: 0,
            events: [
              _eventJson(1, text: 'event 1'),
              _eventJson(2, text: 'event 2'),
            ],
          ),
          _gapPage(generation: _generationOne, after: 2, through: 4),
        ]);
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _device);

      final snapshot = await repository.loadGatewayRecovery('gateway-1');
      expect(snapshot!.pendingAckCursor, equals(null));
      expect(snapshot.acknowledgedCursor, 2);
      expect(relay.acknowledgedCursors, [4, 2]);
      expect(relay.operations.indexOf('page-v2-2'), isNonNegative);
      expect(
        relay.operations.indexOf('ack-v2-2'),
        greaterThan(relay.operations.indexOf('page-v2-2')),
      );
    },
  );

  test('a lower repair page cannot erase higher ACK debt', () async {
    await _seedPending(repository, through: 4);
    final relay = _RecoveryRelay()
      ..ackErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          code: HermesRelayErrorCode.invalidAckCursor,
        ),
      )
      ..pageResults.add(
        _eventsPage(
          generation: _generationOne,
          after: 0,
          events: [
            _eventJson(1, text: 'event 1'),
            _eventJson(2, text: 'event 2'),
          ],
        ),
      );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await session.start(localDeviceId: _device);

    final snapshot = await repository.loadGatewayRecovery('gateway-1');
    expect(snapshot!.receiveCursor, 4);
    expect(snapshot.acknowledgedCursor, 0);
    expect(snapshot.pendingAckCursor, 4);
    expect(snapshot.recoveryState, HermesRecoveryState.missingAckProof);
    expect(relay.acknowledgedCursors, [4]);
    expect(relay.sockets, isEmpty);
  });

  test('empty repair blocks durably and restart does not hot loop', () async {
    await _seedPending(repository, through: 2);
    final firstRelay = _RecoveryRelay()
      ..ackErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          code: HermesRelayErrorCode.invalidAckCursor,
        ),
      );
    final firstSession = HermesRelaySession(
      repository: repository,
      relay: firstRelay,
      identityGuard: guard,
    );

    await firstSession.start(localDeviceId: _device);
    await firstSession.dispose(cause: HermesSocketRetireCause.lifecycle);

    var snapshot = await repository.loadGatewayRecovery('gateway-1');
    expect(snapshot!.recoveryState, HermesRecoveryState.missingAckProof);
    expect(snapshot.pendingAckCursor, 2);
    expect(firstRelay.sockets, isEmpty);

    final secondRelay = _RecoveryRelay();
    final secondSession = HermesRelaySession(
      repository: repository,
      relay: secondRelay,
      identityGuard: guard,
    );
    addTearDown(
      () => secondSession.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await secondSession.start(localDeviceId: _device);

    snapshot = await repository.loadGatewayRecovery('gateway-1');
    expect(snapshot!.recoveryState, HermesRecoveryState.missingAckProof);
    expect(secondRelay.pageCalls, 0);
    expect(secondRelay.acknowledgedCursors, isEmpty);
    expect(secondRelay.sockets, isEmpty);
  });

  test(
    'unchanged cursor-ahead blocks once and a new generation resumes',
    () async {
      await _seedAcknowledged(repository, through: 1);
      final relay = _RecoveryRelay()
        ..pageResults.add(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            code: HermesRelayErrorCode.cursorAhead,
          ),
        );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _device);

      var snapshot = await repository.loadGatewayRecovery('gateway-1');
      expect(snapshot!.recoveryState, HermesRecoveryState.cursorAhead);
      expect((snapshot.receiveCursor, snapshot.acknowledgedCursor), (1, 1));
      expect(relay.pageCalls, 1);
      expect(relay.sockets, isEmpty);

      relay.generationByGateway['gateway-1'] = _generationTwo;
      relay.pageResults.add(
        _eventsPage(
          generation: _generationTwo,
          after: 0,
          events: [_eventJson(1, text: 'event 1')],
        ),
      );
      await session.synchronizeNow();

      snapshot = await repository.loadGatewayRecovery('gateway-1');
      expect(snapshot!.deviceGeneration, _generationTwo);
      expect(snapshot.recoveryState, HermesRecoveryState.normal);
      expect((snapshot.receiveCursor, snapshot.acknowledgedCursor), (1, 1));
      expect(relay.sockets, hasLength(1));
    },
  );

  test(
    'same-generation mismatch is bounded until a new generation appears',
    () async {
      await _seedAcknowledged(repository, through: 1);
      final relay = _RecoveryRelay()
        ..pageError = const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          code: HermesRelayErrorCode.deviceGenerationMismatch,
        );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _device);
      expect(relay.pageCalls, 1);
      expect(relay.sockets, isEmpty);
      expect(
        relay.operations.where(
          (operation) => operation == 'register-v2-gateway-1',
        ),
        hasLength(2),
      );

      await session.synchronizeNow();
      expect(relay.pageCalls, 2);
      expect(relay.sockets, isEmpty);

      relay.pageError = null;
      relay.generationByGateway['gateway-1'] = _generationTwo;
      relay.pageResults.add(
        _eventsPage(
          generation: _generationTwo,
          after: 0,
          events: [_eventJson(1, text: 'event 1')],
        ),
      );
      await session.synchronizeNow();

      final snapshot = await repository.loadGatewayRecovery('gateway-1');
      expect(snapshot!.deviceGeneration, _generationTwo);
      expect(snapshot.recoveryState, HermesRecoveryState.normal);
      expect(relay.sockets, hasLength(1));
    },
  );

  test(
    'legacy foreign proof stops the full pass before any registration',
    () async {
      await _bind(
        repository,
        gatewayId: 'gateway-healthy',
        channelId: 'channel-healthy',
        deviceId: _device,
      );
      await _bind(
        repository,
        gatewayId: 'gateway-foreign',
        channelId: 'channel-foreign',
        deviceId: _oldDevice,
      );
      await _adopt(
        repository,
        gatewayId: 'gateway-foreign',
        deviceId: _oldDevice,
        generation: _generationOne,
      );
      final before = await repository.loadGatewayRecovery('gateway-foreign');
      final relay = _RecoveryRelay.legacy();
      relay.gateways
        ..clear()
        ..addAll(const [
          HermesRelayGateway(gatewayId: 'gateway-healthy', active: true),
          HermesRelayGateway(gatewayId: 'gateway-foreign', active: true),
        ]);
      relay.channelsByGateway.addAll({
        'gateway-healthy': const [
          HermesRelayChannel(
            gatewayId: 'gateway-healthy',
            channelId: 'channel-healthy',
            displayName: 'Healthy',
            archived: false,
          ),
        ],
        'gateway-foreign': const [
          HermesRelayChannel(
            gatewayId: 'gateway-foreign',
            channelId: 'channel-foreign',
            displayName: 'Foreign',
            archived: false,
          ),
        ],
      });
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _device);

      final after = await repository.loadGatewayRecovery('gateway-foreign');
      expect(relay.operations, isNot(contains('register-v1')));
      expect(relay.sockets, isEmpty);
      expect(after!.recipientId, before!.recipientId);
      expect(after.deviceGeneration, before.deviceGeneration);
      expect(after.receiveCursor, before.receiveCursor);
    },
  );

  test('legacy restore adopts a new UUID but pauses the same UUID', () async {
    await _bind(repository, deviceId: _oldDevice);
    final channel = await db.select(db.hermesChannelBindings).getSingle();
    await repository.queueText(
      conversationId: channel.conversationId,
      text: 'legacy restored work stays quarantined',
    );
    await repository.quarantineRestoredCandidate();
    final relay = _RecoveryRelay.legacy();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    await session.start(localDeviceId: _device);
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);

    var snapshot = await repository.loadGatewayRecovery('gateway-1');
    expect(snapshot!.recipientId, _device);
    expect(snapshot.restoredAwaitingRecipient, isFalse);
    expect(relay.operations, contains('register-v1'));
    expect(relay.sockets, hasLength(1));
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.needsReview,
    );

    await (db.update(db.hermesGatewayAccounts)).write(
      const HermesGatewayAccountsCompanion(
        restoredAwaitingRecipient: Value(true),
      ),
    );
    final sameRelay = _RecoveryRelay.legacy();
    final sameSession = HermesRelaySession(
      repository: repository,
      relay: sameRelay,
      identityGuard: guard,
    );
    addTearDown(
      () => sameSession.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await sameSession.start(localDeviceId: _device);

    snapshot = await repository.loadGatewayRecovery('gateway-1');
    expect(snapshot!.restoredAwaitingRecipient, isTrue);
    expect(sameRelay.operations, isNot(contains('register-v1')));
    expect(sameRelay.sockets, isEmpty);
    expect(
      (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
      HermesGatewayAvailability.available,
    );
    expect(
      (await db.select(db.hermesChannelBindings).getSingle()).availability,
      HermesChannelAvailability.available,
    );
  });

  for (final restoredDevice in [_device, _oldDevice]) {
    test('v2 validates a ${restoredDevice == _device ? 'same' : 'new'} UUID '
        'without releasing restored outbox', () async {
      await _bind(repository, deviceId: restoredDevice);
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      await repository.queueText(
        conversationId: channel.conversationId,
        text: 'restored delivery stays quarantined',
      );
      await repository.quarantineRestoredCandidate();
      final relay = _RecoveryRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _device);

      final snapshot = await repository.loadGatewayRecovery('gateway-1');
      expect(snapshot!.recipientId, _device);
      expect(snapshot.deviceGeneration, _generationOne);
      expect(snapshot.restoredAwaitingRecipient, isFalse);
      final outbox = await db.select(db.hermesOutboxItems).getSingle();
      expect(outbox.state, HermesOutboxState.needsReview);
      expect(outbox.reasonCode, HermesOutboxReasonCode.restoredDeliveryUnknown);
      expect(relay.operations, isNot(contains('submit-v2')));
    });
  }

  test('one blocked v2 gateway does not stop a healthy gateway', () async {
    await _bind(repository, deviceId: _device);
    var blocked = await _adopt(
      repository,
      gatewayId: 'gateway-1',
      deviceId: _device,
      generation: _generationOne,
    );
    blocked = await repository.blockRecovery(
      blocked.fence,
      state: HermesRecoveryState.cursorAhead,
    );
    await _bind(
      repository,
      gatewayId: 'gateway-2',
      channelId: 'channel-2',
      deviceId: _device,
    );
    await _adopt(
      repository,
      gatewayId: 'gateway-2',
      deviceId: _device,
      generation: _generationTwo,
    );
    final relay = _RecoveryRelay();
    relay.gateways.add(
      const HermesRelayGateway(gatewayId: 'gateway-2', active: true),
    );
    relay.channelsByGateway['gateway-2'] = const [
      HermesRelayChannel(
        gatewayId: 'gateway-2',
        channelId: 'channel-2',
        displayName: 'Healthy',
        archived: false,
      ),
    ];
    relay.generationByGateway['gateway-2'] = _generationTwo;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await session.start(localDeviceId: _device);

    expect(relay.openedGatewayIds, ['gateway-2']);
    expect(relay.operations, contains('register-v2-gateway-1'));
    expect(relay.operations, contains('register-v2-gateway-2'));
    expect(
      relay.operations.indexOf('list-channels-gateway-2'),
      lessThan(relay.operations.indexOf('register-v2-gateway-1')),
    );
    expect(
      (await repository.loadGatewayRecovery('gateway-1'))!.recoveryState,
      HermesRecoveryState.cursorAhead,
    );
  });

  test(
    'lost ownership after held registration cannot adopt or start work',
    () async {
      var currentUser = 'account-one';
      guard = SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('account-one'),
        currentSupabaseUserId: () => currentUser,
      );
      await _bind(repository, deviceId: _device);
      final relay = _RecoveryRelay()..holdNextRegistration();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      final started = session.start(localDeviceId: _device);
      await relay.registrationEntered!.future;

      expect(
        (await repository.loadGatewayRecovery('gateway-1'))!.deviceGeneration,
        equals(null),
      );
      expect(relay.pageCalls, 0);
      expect(relay.sockets, isEmpty);

      currentUser = 'account-two';
      relay.releaseRegistration();
      await expectLater(started, throwsA(isA<SyncOwnershipException>()));

      expect(
        (await repository.loadGatewayRecovery('gateway-1'))!.deviceGeneration,
        equals(null),
      );
      expect(relay.sockets, isEmpty);
    },
  );

  test('a mismatched registered UUID is rejected before adoption', () async {
    final relay = _RecoveryRelay()..registeredDeviceId = _oldDevice;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await expectLater(
      session.start(localDeviceId: _device),
      throwsA(isA<HermesRelayWireException>()),
    );

    expect(await repository.loadGatewayRecovery('gateway-1'), equals(null));
    expect(await db.select(db.hermesChannelBindings).get(), isEmpty);
    expect(relay.sockets, isEmpty);
  });

  test('held initial page and ACK both stay before socket and push', () async {
    final relay = _RecoveryRelay()
      ..pageResults.add(
        _eventsPage(
          generation: _generationOne,
          after: 0,
          events: [_eventJson(1, text: 'held recovery')],
        ),
      )
      ..holdNextPage()
      ..holdNextAcknowledgement();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    final started = session.start(
      localDeviceId: _device,
      pushTokenSource: _RecoveryPushSource(),
    );
    await relay.pageEntered!.future;
    expect(relay.sockets, isEmpty);
    expect(relay.operations, isNot(contains('push-put')));

    relay.releasePage();
    await relay.acknowledgementEntered!.future;
    expect(relay.sockets, isEmpty);
    expect(relay.operations, isNot(contains('push-put')));

    relay.releaseAcknowledgement();
    await started;
    expect(relay.sockets, hasLength(1));
    expect(relay.operations, contains('push-put'));
  });

  test(
    'a fake ACK with the wrong exact target cannot change receipts',
    () async {
      await _seedPending(repository, through: 2);
      final relay = _RecoveryRelay()..ackResponseThroughCursor = 1;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await expectLater(
        session.start(localDeviceId: _device),
        throwsA(isA<HermesRelayWireException>()),
      );

      final snapshot = await repository.loadGatewayRecovery('gateway-1');
      expect(snapshot!.acknowledgedCursor, 0);
      expect(snapshot.pendingAckCursor, 2);
      expect(relay.sockets, isEmpty);
    },
  );
}

Future<void> _bind(
  DriftHermesMessengerRepository repository, {
  String gatewayId = 'gateway-1',
  String channelId = 'channel-1',
  required String deviceId,
}) => repository.bindChannel(
  gatewayId: gatewayId,
  localDeviceId: deviceId,
  channelId: channelId,
  displayName: 'Helper',
);

Future<HermesGatewayRecoverySnapshot> _adopt(
  DriftHermesMessengerRepository repository, {
  required String gatewayId,
  required String deviceId,
  required String generation,
}) async {
  final stored = await repository.loadGatewayRecovery(gatewayId);
  return repository.adoptRecipient(
    HermesRecipientAdoption(
      gatewayId: gatewayId,
      registeredRecipientId: deviceId,
      registeredDeviceGeneration: generation,
      protocol: HermesRecipientProtocol.version2,
      expectedStoredEpoch: stored == null
          ? null
          : HermesStoredRecipientEpoch(
              recipientId: stored.recipientId,
              deviceGeneration: stored.deviceGeneration,
            ),
    ),
  );
}

Future<void> _seedPending(
  DriftHermesMessengerRepository repository, {
  required int through,
}) async {
  await _bind(repository, deviceId: _device);
  var snapshot = await _adopt(
    repository,
    gatewayId: 'gateway-1',
    deviceId: _device,
    generation: _generationOne,
  );
  snapshot = await repository.persistNormalRealPage(
    HermesRecoveryRealPage(
      fence: snapshot.fence,
      requestedAfterCursor: 0,
      nextCursor: through,
      events: [
        for (var sequence = 1; sequence <= through; sequence++)
          _remoteEvent(sequence, text: 'event $sequence'),
      ],
    ),
  );
  expect(snapshot.pendingAckCursor, through);
}

Future<void> _seedAcknowledged(
  DriftHermesMessengerRepository repository, {
  required int through,
}) async {
  await _seedPending(repository, through: through);
  final snapshot = await repository.loadGatewayRecovery('gateway-1');
  await repository.confirmExactAcknowledgement(
    snapshot!.fence,
    acknowledgedCursor: through,
  );
}

HermesRemoteEvent _remoteEvent(
  int sequence, {
  HermesRemoteEventKind kind = HermesRemoteEventKind.message,
  required String text,
  String? messageId,
}) => HermesRemoteEvent(
  kind: kind,
  channelId: 'channel-1',
  eventId: 'event-$sequence',
  relayMessageId: messageId ?? 'message-$sequence',
  sequence: sequence,
  direction: HermesMessageDirection.inbound,
  text: text,
  createdAt: DateTime.fromMillisecondsSinceEpoch(1000 + sequence, isUtc: true),
);

Map<String, Object?> _eventJson(
  int sequence, {
  String type = 'message_created',
  required String text,
  String? messageId,
}) => {
  'eventId': 'event-$sequence',
  'sequence': sequence,
  'createdAt': 1000 + sequence,
  'type': type,
  'gatewayId': 'gateway-1',
  'channelId': 'channel-1',
  'messageId': messageId ?? 'message-$sequence',
  'direction': 'hermes_to_app',
  'content': text,
  'metadata': const {
    'version': 1,
    'contentKind': 'text',
    'textFormat': 'plain',
  },
};

HermesRelayEventPageV2 _eventsPage({
  required String generation,
  required int after,
  required List<Map<String, Object?>> events,
}) => HermesRelayEventPageV2.fromJson(
  {
    'protocolVersion': 2,
    'kind': 'events',
    'deviceGeneration': generation,
    'events': events,
    'nextCursor': events.last['sequence'],
  },
  expectedGatewayId: 'gateway-1',
  expectedDeviceGeneration: generation,
  afterCursor: after,
  limit: 50,
);

HermesRelayEventPageV2 _gapPage({
  required String generation,
  required int after,
  required int through,
}) => HermesRelayEventPageV2.fromJson(
  {
    'protocolVersion': 2,
    'kind': 'gap',
    'deviceGeneration': generation,
    'events': const <Object>[],
    'gap': {
      'fromExclusive': after,
      'throughCursor': through,
      'reason': 'history_unavailable',
    },
    'nextCursor': through,
  },
  expectedGatewayId: 'gateway-1',
  expectedDeviceGeneration: generation,
  afterCursor: after,
  limit: 50,
);

final class _RecoveryRelay
    implements HermesRelayTransport, HermesRelayVersionedTransport {
  _RecoveryRelay()
    : descriptor = HermesRelayProtocolDescriptor.fromJson({
        'protocolVersion': 2,
        'capabilities': const [
          'typed_text_actions',
          'typed_text_events',
          'history_gaps',
        ],
        'actions': const ['send_text'],
        'eventTypes': const ['message_created', 'message_edited'],
      });

  _RecoveryRelay.legacy()
    : descriptor = HermesRelayProtocolDescriptor.legacyV1();

  final HermesRelayProtocolDescriptor descriptor;
  final operations = <String>[];
  final usedProtocols = <HermesRelayProtocolDescriptor>[];
  final gateways = <HermesRelayGateway>[
    const HermesRelayGateway(gatewayId: 'gateway-1', active: true),
  ];
  final channelsByGateway = <String, List<HermesRelayChannel>>{
    'gateway-1': const [
      HermesRelayChannel(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        displayName: 'Helper',
        archived: false,
      ),
    ],
  };
  final generationByGateway = <String, String>{'gateway-1': _generationOne};
  final pageResults = <Object>[];
  final ackErrors = <Object>[];
  final acknowledgedCursors = <int>[];
  final sockets = <_RecoverySocket>[];
  final openedGatewayIds = <String>[];
  int pageCalls = 0;
  Object? pageError;
  String? registeredDeviceId;
  int? discoveryMaximumVersion;
  Set<HermesRelayProtocolCapability>? discoveryCapabilities;
  int? ackResponseThroughCursor;
  Completer<void>? registrationEntered;
  Completer<void>? _registrationRelease;
  Completer<void>? pageEntered;
  Completer<void>? _pageRelease;
  Completer<void>? acknowledgementEntered;
  Completer<void>? _acknowledgementRelease;

  void holdNextRegistration() {
    registrationEntered = Completer<void>();
    _registrationRelease = Completer<void>();
  }

  void releaseRegistration() => _registrationRelease?.complete();

  void holdNextPage() {
    pageEntered = Completer<void>();
    _pageRelease = Completer<void>();
  }

  void releasePage() => _pageRelease?.complete();

  void holdNextAcknowledgement() {
    acknowledgementEntered = Completer<void>();
    _acknowledgementRelease = Completer<void>();
  }

  void releaseAcknowledgement() => _acknowledgementRelease?.complete();

  @override
  Future<HermesRelayProtocolDescriptor> discoverProtocol({
    int maximumVersion = 2,
    Set<HermesRelayProtocolCapability> acceptedCapabilities =
        hermesRelaySupportedCapabilities,
  }) async {
    operations.add('discover');
    discoveryMaximumVersion = maximumVersion;
    discoveryCapabilities = Set.unmodifiable(acceptedCapabilities);
    return descriptor;
  }

  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async {
    operations.add('list-gateways');
    return List.unmodifiable(gateways);
  }

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async {
    operations.add('list-channels-$gatewayId');
    return List.unmodifiable(channelsByGateway[gatewayId] ?? const []);
  }

  @override
  Future<HermesRelayDevice> registerDevice(
    String gatewayId,
    String deviceId,
  ) async {
    operations.add('register-v1');
    return HermesRelayDevice(deviceId: deviceId, createdAt: 1);
  }

  @override
  Future<HermesRelayVersionedDevice> registerDeviceV2(
    String gatewayId,
    String deviceId, {
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    operations.add('register-v2-$gatewayId');
    usedProtocols.add(protocol);
    final registrationRelease = _registrationRelease;
    if (registrationRelease != null) {
      registrationEntered?.complete();
      await registrationRelease.future;
      _registrationRelease = null;
    }
    return HermesRelayVersionedDevice.fromJson({
      'protocolVersion': 2,
      'deviceId': registeredDeviceId ?? deviceId,
      'createdAt': 1,
      'deviceGeneration': generationByGateway[gatewayId] ?? _generationOne,
    });
  }

  @override
  Future<HermesRelayEventPageV2> pageEventsV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int afterCursor,
    int limit = 50,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    operations.add('page-v2-$afterCursor');
    usedProtocols.add(protocol);
    pageCalls++;
    final pageRelease = _pageRelease;
    if (pageRelease != null) {
      pageEntered?.complete();
      await pageRelease.future;
      _pageRelease = null;
    }
    final configuredPageError = pageError;
    if (configuredPageError != null) throw configuredPageError;
    if (pageResults.isNotEmpty) {
      final result = pageResults.removeAt(0);
      if (result is HermesRelayEventPageV2) return result;
      throw result;
    }
    return HermesRelayEventPageV2.fromJson(
      {
        'protocolVersion': 2,
        'kind': 'empty',
        'deviceGeneration': deviceGeneration,
        'events': const <Object>[],
        'nextCursor': afterCursor,
      },
      expectedGatewayId: gatewayId,
      expectedDeviceGeneration: deviceGeneration,
      afterCursor: afterCursor,
      limit: limit,
    );
  }

  @override
  Future<HermesRelayAcknowledgementV2> acknowledgeV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int throughCursor,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    operations.add('ack-v2-$throughCursor');
    usedProtocols.add(protocol);
    acknowledgedCursors.add(throughCursor);
    final acknowledgementRelease = _acknowledgementRelease;
    if (acknowledgementRelease != null) {
      acknowledgementEntered?.complete();
      await acknowledgementRelease.future;
      _acknowledgementRelease = null;
    }
    if (ackErrors.isNotEmpty) throw ackErrors.removeAt(0);
    final responseCursor = ackResponseThroughCursor ?? throughCursor;
    return HermesRelayAcknowledgementV2.fromJson(
      {
        'protocolVersion': 2,
        'deviceGeneration': deviceGeneration,
        'throughCursor': responseCursor,
      },
      expectedDeviceGeneration: deviceGeneration,
      expectedThroughCursor: responseCursor,
    );
  }

  @override
  Future<HermesRelayMessageAccepted> submitAction({
    required String gatewayId,
    String? deviceId,
    String? deviceGeneration,
    int? capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelaySendTextAction action,
  }) async {
    operations.add('submit-v2');
    usedProtocols.add(protocol);
    return HermesRelayMessageAccepted.fromJson({
      'protocolVersion': 2,
      'type': 'message_accepted',
      'gatewayId': gatewayId,
      'channelId': action.channelId,
      'messageId': action.clientMessageId,
      'bufferId': 'buffer-1',
      'eventId': 'submitted-event-1',
      'sequence': 100,
    });
  }

  @override
  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  }) async {
    operations.add('page-v1-$afterCursor');
    return HermesRelayEventPage(events: const [], nextCursor: afterCursor);
  }

  @override
  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  }) async {
    operations.add('ack-v1-$throughCursor');
  }

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) async => HermesRelaySubmission(
    gatewayId: gatewayId,
    channelId: channelId,
    messageId: clientMessageId,
    bufferId: 'buffer-v1',
    eventId: 'event-v1',
    sequence: 1,
  );

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) async {
    operations.add('open-live');
    openedGatewayIds.add(gatewayId);
    final socket = _RecoverySocket();
    sockets.add(socket);
    return socket;
  }

  @override
  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  }) async {
    operations.add('push-put');
  }

  @override
  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  }) async {
    operations.add('push-delete');
  }
}

final class _RecoverySocket implements HermesRelayLiveSocket {
  final controller = StreamController<Object?>();
  bool _listened = false;

  @override
  Future<void> close() async {
    if (!_listened) unawaited(controller.stream.drain<void>());
    await controller.close();
  }

  @override
  Stream<Object?> get frames {
    _listened = true;
    return controller.stream;
  }

  @override
  Future<void> get ready async {}
}

final class _RecoveryPushSource implements HermesPushTokenSource {
  @override
  Future<HermesPushToken?> currentToken() async =>
      const HermesPushToken(HermesPushProvider.fcm, 'private-test-token');

  @override
  Stream<HermesPushToken?> get tokenChanges => const Stream.empty();
}
