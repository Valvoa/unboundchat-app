// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm_coordinator.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

void main() {
  test(
    'offline database reopen recovers an orphaned sending attempt',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'hermes_offline_outbox_restart_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final file = File('${tempDir.path}/hermes.sqlite');
      final attemptedAt = DateTime.now().toUtc();

      var db = AppDatabase.forTesting(NativeDatabase(file));
      var repository = DriftHermesMessengerRepository(
        db,
        now: () => attemptedAt,
        clientMessageIdGenerator: () => 'orphaned-client-id',
      );
      final binding = await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: 'device-1',
        channelId: 'channel-1',
        displayName: 'Offline restart helper',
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
                  displayName: 'Offline restart helper',
                  archived: false,
                ),
              ],
            ),
          ],
        ),
      );
      final queued = await repository.queueText(
        conversationId: binding.conversationId,
        text: 'recover me without a network session',
      );
      await repository.claimEligibleOutboxAttempts('gateway-1');
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.attempting,
      );
      await db.close();

      db = AppDatabase.forTesting(NativeDatabase(file));
      repository = DriftHermesMessengerRepository(db);
      addTearDown(db.close);
      final delivery = await repository
          .watchConversationDelivery(binding.conversationId)
          .first;

      final recovered = await db.select(db.hermesOutboxItems).getSingle();
      expect(recovered.state, HermesOutboxState.backoff);
      expect(recovered.attemptFence, 2);
      expect(recovered.reasonCode, HermesOutboxReasonCode.interruptedAttempt);
      expect(
        delivery.messages[queued.localMessageId]!.status,
        HermesMessageDeliveryStatus.queued,
      );
    },
  );

  test(
    'offline history quarantines boundary and backward-clock work after reopen',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'hermes_offline_outbox_aging_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final file = File('${tempDir.path}/hermes.sqlite');
      final observedNow = DateTime.now().toUtc();

      var db = AppDatabase.forTesting(NativeDatabase(file));
      var nextClientId = 0;
      var repository = DriftHermesMessengerRepository(
        db,
        now: () => observedNow,
        clientMessageIdGenerator: () => 'aging-${++nextClientId}',
      );
      final binding = await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: 'device-1',
        channelId: 'channel-1',
        displayName: 'Offline aging helper',
      );
      final boundary = await repository.queueText(
        conversationId: binding.conversationId,
        text: 'exactly at the observed retry boundary',
      );
      final backward = await repository.queueText(
        conversationId: binding.conversationId,
        text: 'last attempt is in the observed future',
      );
      final neverAttempted = await repository.queueText(
        conversationId: binding.conversationId,
        text: 'old offline work that was never attempted',
      );
      final bindings = await db.select(db.hermesMessageBindings).get();
      final outbox = await (db.select(
        db.hermesOutboxItems,
      )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
      int outboxIdFor(int localMessageId) {
        final bindingId = bindings
            .singleWhere((row) => row.localMessageId == localMessageId)
            .id;
        return outbox
            .singleWhere((row) => row.messageBindingId == bindingId)
            .id;
      }

      await (db.update(db.hermesOutboxItems)..where(
            (table) => table.id.equals(outboxIdFor(boundary.localMessageId)),
          ))
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.backoff),
              attemptFence: const Value(1),
              retryCount: const Value(1),
              firstAttemptAt: Value(
                observedNow.subtract(const Duration(days: 28)),
              ),
              lastAttemptAt: Value(
                observedNow.subtract(const Duration(days: 28)),
              ),
              nextAttemptAt: Value(observedNow.add(const Duration(days: 1))),
              reasonCode: const Value(HermesOutboxReasonCode.timedOut),
            ),
          );
      await (db.update(db.hermesOutboxItems)..where(
            (table) => table.id.equals(outboxIdFor(backward.localMessageId)),
          ))
          .write(
            HermesOutboxItemsCompanion(
              state: const Value(HermesOutboxState.queued),
              attemptFence: const Value(1),
              retryCount: const Value(1),
              firstAttemptAt: Value(
                observedNow.subtract(const Duration(days: 1)),
              ),
              lastAttemptAt: Value(observedNow.add(const Duration(hours: 1))),
              reasonCode: const Value(HermesOutboxReasonCode.timedOut),
            ),
          );
      await (db.update(db.hermesOutboxItems)..where(
            (table) =>
                table.id.equals(outboxIdFor(neverAttempted.localMessageId)),
          ))
          .write(
            HermesOutboxItemsCompanion(
              createdAt: Value(observedNow.subtract(const Duration(days: 90))),
            ),
          );
      await db.close();

      db = AppDatabase.forTesting(NativeDatabase(file));
      repository = DriftHermesMessengerRepository(db);
      addTearDown(db.close);
      final delivery = await repository
          .watchConversationDelivery(binding.conversationId)
          .first;
      final reopened = await (db.select(
        db.hermesOutboxItems,
      )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();

      expect(reopened[0].state, HermesOutboxState.needsReview);
      expect(reopened[0].reasonCode, HermesOutboxReasonCode.retryWindowExpired);
      expect(reopened[1].state, HermesOutboxState.needsReview);
      expect(reopened[1].reasonCode, HermesOutboxReasonCode.clockInconsistent);
      expect(reopened[2].state, HermesOutboxState.queued);
      expect(reopened[2].firstAttemptAt, isNull);
      expect(delivery.blockedReviewMessageId, boundary.localMessageId);
      expect(
        delivery.messages[backward.localMessageId]!.status,
        HermesMessageDeliveryStatus.needsReview,
      );
      expect(
        delivery.messages[neverAttempted.localMessageId]!.status,
        HermesMessageDeliveryStatus.queued,
      );
    },
  );

  test('Hermes delivery state survives database close and reopen', () async {
    final relayCreatedAt = DateTime.utc(2026, 8, 31, 22, 30, 0, 456);
    var clock = DateTime.utc(2026, 9, 6, 12);
    final tempDir = await Directory.systemTemp.createTemp(
      'hermes_messenger_restart_',
    );
    addTearDown(() => tempDir.delete(recursive: true));
    final file = File('${tempDir.path}/hermes.sqlite');

    var db = AppDatabase.forTesting(NativeDatabase(file));
    var repository = DriftHermesMessengerRepository(
      db,
      clientMessageIdGenerator: () => 'stable-client-id',
      now: () => clock,
    );
    final binding = await repository.bindChannel(
      gatewayId: 'gateway-1',
      localDeviceId: 'device-1',
      channelId: 'channel-1',
      displayName: 'Restart helper',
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
                displayName: 'Restart helper',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
    await repository.queueText(
      conversationId: binding.conversationId,
      text: 'same text after restart',
    );
    final firstAttempt = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    await repository.finishOutboxAttempt(
      firstAttempt,
      HermesOutboxOutcome.temporary(
        reasonCode: HermesOutboxReasonCode.networkUnavailable,
        retryAt: clock.add(const Duration(seconds: 2)),
      ),
    );
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 8,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'channel-1',
          eventId: 'event-8',
          relayMessageId: 'relay-message-8',
          sequence: 8,
          direction: HermesMessageDirection.inbound,
          text: 'remote state after restart',
          createdAt: relayCreatedAt,
        ),
      ],
    );
    await repository.advanceAcknowledgedCursor(
      gatewayId: 'gateway-1',
      cursor: 6,
    );
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(file));
    repository = DriftHermesMessengerRepository(db, now: () => clock);
    final snapshot = await repository.loadGatewayDeliverySnapshot('gateway-1');

    expect(snapshot, isNotNull);
    expect(
      await repository.findConversationId(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
      ),
      binding.conversationId,
    );
    expect(snapshot!.localDeviceId, 'device-1');
    expect(snapshot.receiveCursor, 8);
    expect(snapshot.acknowledgedCursor, 6);
    expect(snapshot.pendingItems, hasLength(1));
    expect(snapshot.pendingItems.single.channelId, 'channel-1');
    expect(snapshot.pendingItems.single.clientMessageId, 'stable-client-id');
    expect(snapshot.pendingItems.single.text, 'same text after restart');
    expect(await db.select(db.hermesGatewayAccounts).get(), hasLength(1));
    expect(await db.select(db.hermesChannelBindings).get(), hasLength(1));
    expect(
      (await db.select(db.hermesChannelBindings).get())
          .single
          .lastAppliedSequence,
      8,
    );
    expect(await db.select(db.hermesMessageBindings).get(), hasLength(2));
    expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
    var outboxItem = await db.select(db.hermesOutboxItems).getSingle();
    expect(outboxItem.state, HermesOutboxState.backoff);
    expect(outboxItem.retryCount, 1);
    expect(outboxItem.firstAttemptAt?.toUtc(), clock);
    expect(outboxItem.lastAttemptAt?.toUtc(), clock);
    expect(
      outboxItem.nextAttemptAt?.toUtc(),
      clock.add(const Duration(seconds: 2)),
    );
    final earlyClaim = await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    );
    expect(earlyClaim.attempts, isEmpty);
    expect(
      earlyClaim.nextWakeAt?.toUtc(),
      clock.add(const Duration(seconds: 2)),
    );
    clock = clock.add(const Duration(seconds: 2));
    final retried = (await repository.claimEligibleOutboxAttempts(
      'gateway-1',
    )).attempts.single;
    expect(retried.clientMessageId, 'stable-client-id');
    expect(retried.retryCount, 2);
    outboxItem = await db.select(db.hermesOutboxItems).getSingle();
    expect(outboxItem.state, HermesOutboxState.attempting);
    final remoteMessage = (await db.select(db.messages).get()).singleWhere(
      (message) => message.content == 'remote state after restart',
    );
    expect(remoteMessage.createdAt.toUtc(), DateTime.utc(2026, 8, 31, 22, 30));
    final remoteBinding = (await db.select(db.hermesMessageBindings).get())
        .singleWhere((binding) => binding.relayMessageId == 'relay-message-8');
    expect(
      remoteBinding.relayCreatedAtMs,
      relayCreatedAt.millisecondsSinceEpoch,
    );
    await db.close();
  });

  test(
    'recovery debt and history gaps survive each restart boundary',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'hermes_recovery_restart_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final file = File('${tempDir.path}/hermes.sqlite');
      const recipient = '11111111-1111-4111-8111-111111111111';
      const generation = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

      var db = AppDatabase.forTesting(NativeDatabase(file));
      var repository = DriftHermesMessengerRepository(db);
      await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: recipient,
        channelId: 'channel-1',
        displayName: 'Recovery restart helper',
      );
      var snapshot = await repository.adoptRecipient(
        const HermesRecipientAdoption(
          gatewayId: 'gateway-1',
          registeredRecipientId: recipient,
          registeredDeviceGeneration: generation,
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: HermesStoredRecipientEpoch(
            recipientId: recipient,
            deviceGeneration: null,
          ),
        ),
      );
      snapshot = await repository.persistNormalRealPage(
        _restartRecoveryPage(snapshot, 0, 10),
      );
      snapshot = await repository.confirmExactAcknowledgement(
        snapshot.fence,
        acknowledgedCursor: 3,
      );
      await db.close();

      db = AppDatabase.forTesting(NativeDatabase(file));
      repository = DriftHermesMessengerRepository(db);
      snapshot = (await repository.loadGatewayRecovery('gateway-1'))!;
      expect(
        (
          snapshot.receiveCursor,
          snapshot.acknowledgedCursor,
          snapshot.pendingAckCursor,
        ),
        (10, 3, 10),
      );
      snapshot = await repository.persistRepairRealPage(
        _restartRecoveryPage(snapshot, 3, 6),
      );
      expect(snapshot.pendingAckCursor, 10);
      await db.close();

      db = AppDatabase.forTesting(NativeDatabase(file));
      repository = DriftHermesMessengerRepository(db);
      snapshot = (await repository.loadGatewayRecovery('gateway-1'))!;
      snapshot = await repository.persistRepairGap(
        HermesRecoveryGapPage(
          fence: snapshot.fence,
          fromExclusive: 6,
          throughCursor: 10,
        ),
        lastRealCursor: 6,
      );
      expect(snapshot.pendingAckCursor, 6);
      await db.close();

      db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(db.close);
      repository = DriftHermesMessengerRepository(db);
      snapshot = (await repository.loadGatewayRecovery('gateway-1'))!;
      expect(snapshot.historyGaps, hasLength(1));
      expect(
        (
          snapshot.historyGaps.single.fromExclusive,
          snapshot.historyGaps.single.throughCursor,
        ),
        (6, 10),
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
    'delivery snapshot handles history above the SQLite bind limit',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(db);
      final binding = await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: 'device-1',
        channelId: 'channel-1',
        displayName: 'Large history helper',
      );
      final channel = (await db.select(db.hermesChannelBindings).get()).single;
      await db.customStatement('''
      WITH digits(d) AS (VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)),
      numbers(n) AS (
        SELECT ones.d + tens.d * 10 + hundreds.d * 100 + thousands.d * 1000 + 1
        FROM digits ones, digits tens, digits hundreds, digits thousands
      )
      INSERT INTO messages (conversation_id, content, role, status)
      SELECT ${binding.conversationId}, 'history-' || n, 'user', 'sending'
      FROM numbers WHERE n <= 1100 ORDER BY n
    ''');
      await db.customStatement('''
      INSERT INTO hermes_message_bindings (
        channel_binding_id, local_message_id, author, direction, client_message_id
      )
      SELECT ${channel.id}, id, 'user', 'outbound', 'large-client-' || id
      FROM messages WHERE conversation_id = ${binding.conversationId}
    ''');
      await db.customStatement('''
      INSERT INTO hermes_outbox_items (message_binding_id)
      SELECT id FROM hermes_message_bindings
      WHERE channel_binding_id = ${channel.id}
      ORDER BY id DESC LIMIT 2
    ''');

      final snapshot = await repository.loadGatewayDeliverySnapshot(
        'gateway-1',
      );

      expect(snapshot!.pendingItems.map((item) => item.text).toSet(), {
        'history-1099',
        'history-1100',
      });
    },
  );

  test(
    'cold-start tap waits for auth, catches up after process death, and opens once',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'hermes_fcm_cold_start_',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final file = File('${tempDir.path}/hermes.sqlite');
      const deviceId = '11111111-1111-4111-8111-111111111111';

      // Process one persisted only the channel binding, then died before the
      // notification arrived or any relay catch-up could run.
      var db = AppDatabase.forTesting(NativeDatabase(file));
      var repository = DriftHermesMessengerRepository(db);
      final binding = await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: deviceId,
        channelId: 'channel-1',
        displayName: 'Restart helper',
      );
      await db.close();

      // Process two starts from the same durable database and native signal.
      db = AppDatabase.forTesting(NativeDatabase(file));
      repository = DriftHermesMessengerRepository(db);
      final relay = _RestartRelay();
      var authenticatedUserId = <String?>[null];
      final identity = LocalDataIdentity.authenticated('account-one');
      final guard = SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => authenticatedUserId.single,
      );
      HermesRelaySession? session;
      HermesAndroidFcmActiveSession? activeSession;
      HermesAndroidFcmCoordinator? coordinator;
      final openedConversationIds = <int>[];
      final acknowledgedSignals = <HermesAndroidFcmSignal>[];
      final order = <String>[];
      const tap = HermesAndroidFcmSignal.tap(
        eventType: 'unbound_relay_event',
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        eventId: 'event-1',
        cursor: 1,
      );
      addTearDown(() async {
        await coordinator?.dispose();
        await session?.dispose(cause: HermesSocketRetireCause.lifecycle);
        await db.close();
      });

      coordinator = HermesAndroidFcmCoordinator(
        signalStream: const Stream<HermesAndroidFcmSignal>.empty(),
        loadPendingSignals: () async => const [tap, tap],
        acknowledgeSignal: (signal) async {
          order.add('native-ack');
          acknowledgedSignals.add(signal);
        },
        activeSession: () async => activeSession,
        identityIsCurrent: (candidate, generation) =>
            candidate == identity &&
            generation == 1 &&
            authenticatedUserId.single == 'account-one',
        findConversationId: ({required gatewayId, required channelId}) async {
          final storedMessages = await db.select(db.messages).get();
          expect(
            storedMessages.map((message) => message.content),
            contains('caught up after restart'),
          );
          order.add('lookup-after-commit');
          return repository.findConversationId(
            gatewayId: gatewayId,
            channelId: channelId,
          );
        },
        openConversation: (conversationId) {
          order.add('route');
          openedConversationIds.add(conversationId);
        },
      );

      await coordinator.start();
      expect(openedConversationIds, isEmpty);
      expect(acknowledgedSignals, isEmpty);

      authenticatedUserId = ['account-one'];
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
      );
      await session.start(localDeviceId: deviceId);
      relay.eventAvailable = true;
      activeSession = HermesAndroidFcmActiveSession(
        identity: identity,
        generation: 1,
        synchronizeNow: session.synchronizeNow,
        synchronizeThrough: session.synchronizeGatewayThrough,
      );

      await coordinator.retryPending();
      await coordinator.waitForIdle();

      expect(openedConversationIds, [binding.conversationId]);
      expect(acknowledgedSignals, const [tap]);
      expect(relay.acknowledgedCursors, [1]);
      expect(order, ['lookup-after-commit', 'route', 'native-ack']);
      final snapshot = await repository.loadGatewayDeliverySnapshot(
        'gateway-1',
      );
      expect((snapshot!.receiveCursor, snapshot.acknowledgedCursor), (1, 1));
    },
  );
}

HermesRecoveryRealPage _restartRecoveryPage(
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
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: 'channel-1',
          eventId: 'recovery-event-$sequence',
          relayMessageId: 'recovery-message-$sequence',
          sequence: sequence,
          direction: HermesMessageDirection.inbound,
          text: 'Recovery message $sequence',
          createdAt: DateTime.utc(2026, 9, 1, 0, 0, sequence),
        ),
    ],
  );
}

final class _RestartRelay implements HermesRelayTransport {
  bool eventAvailable = false;
  final acknowledgedCursors = <int>[];
  final sockets = <_RestartSocket>[];

  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async => const [
    HermesRelayGateway(gatewayId: 'gateway-1', active: true),
  ];

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async =>
      const [
        HermesRelayChannel(
          gatewayId: 'gateway-1',
          channelId: 'channel-1',
          displayName: 'Restart helper',
          archived: false,
        ),
      ];

  @override
  Future<HermesRelayDevice> registerDevice(
    String gatewayId,
    String deviceId,
  ) async => HermesRelayDevice(deviceId: deviceId, createdAt: 1);

  @override
  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  }) async {
    if (!eventAvailable || afterCursor >= 1) {
      return HermesRelayEventPage(events: const [], nextCursor: afterCursor);
    }
    return HermesRelayEventPage(
      events: [
        HermesRelayEventDto.fromJson({
          'eventId': 'event-1',
          'sequence': 1,
          'createdAt': 1788244496456,
          'type': 'message_created',
          'gatewayId': gatewayId,
          'channelId': 'channel-1',
          'messageId': 'relay-message-1',
          'direction': 'hermes_to_app',
          'content': 'caught up after restart',
        }),
      ],
      nextCursor: 1,
    );
  }

  @override
  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  }) async {
    acknowledgedCursors.add(throughCursor);
  }

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) async {
    final socket = _RestartSocket();
    sockets.add(socket);
    return socket;
  }

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) => throw UnsupportedError('outbound text is outside this test');

  @override
  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  }) async {}

  @override
  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  }) async {}
}

final class _RestartSocket implements HermesRelayLiveSocket {
  final StreamController<Object?> _controller = StreamController<Object?>();
  bool _framesAccessed = false;

  @override
  Future<void> get ready async {}

  @override
  Stream<Object?> get frames {
    _framesAccessed = true;
    return _controller.stream;
  }

  @override
  Future<void> close() async {
    if (!_framesAccessed) unawaited(_controller.stream.drain<void>());
    await _controller.close();
  }
}
