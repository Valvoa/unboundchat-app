// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show WebSocketException;

import 'package:dio/dio.dart';
import 'package:unboundchat/shared/providers/connectivity_monitor.dart';
import 'package:drift/drift.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/services/hermes/hermes_relay_capabilities.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_live.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../../helpers/test_database.dart';
import '../../../helpers/service_failure_logs.dart';
import 'helpers/hermes_push_test_sources.dart'
    show
        RacingPushSource,
        FailingPushSource,
        HangingPushSource,
        SessionClientAuth;

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late String? currentUser;
  late SyncIdentityGuard guard;

  setUp(() {
    db = createTestDatabase();
    repository = DriftHermesMessengerRepository(db);
    currentUser = 'account-one';
    guard = SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated('account-one'),
      currentSupabaseUserId: () => currentUser,
    );
  });

  tearDown(() => db.close());

  group('socket retirement diagnostics', () {
    late _VersionedFakeRelay relay;
    late HermesRelaySession session;
    late List<String> lines;
    const privateLabel = 'private-socket-retirement-label';

    setUp(() async {
      relay = _VersionedFakeRelay(descriptor: _richDescriptor());
      relay.channelsByGateway['gateway-1'] = const [
        HermesRelayChannel(
          gatewayId: 'gateway-1',
          channelId: 'channel-1',
          displayName: privateLabel,
          archived: false,
        ),
      ];
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      expect(relay.sockets.single.isClosed, isFalse);
      lines = [];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
    });

    void expectRetirement(String cause) {
      final line = lines.singleWhere(
        (line) => line.contains('operation=socket_retire'),
      );
      expect(line, contains('event=api.hermes_live_socket.observed'));
      expect(line, isNot(contains(privateLabel)));
      expect(line, isNot(contains('gateway-1')));
      expect(line.split(' '), contains('cause=$cause'));
      expect(relay.sockets.single.isClosed, isTrue);
    }

    test('session disposal logs the lifecycle cause', () async {
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);

      expectRetirement('lifecycle');
    });

    test('removal from the relay topology logs the sync cycle cause', () async {
      relay.gateways.clear();
      await session.synchronizeNow();

      expectRetirement('sync_cycle');
    });

    test('failed channel read logs the error cause', () async {
      relay.listChannelError = const HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
      );
      // A send's 404 is a relay availability loss: it forgets the applied
      // topology, so the failed read has no known topology to keep.
      relay.v2SubmitError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 404,
      );
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      await repository.queueText(
        conversationId: channel.conversationId,
        text: 'sent to a lost channel',
      );
      await _eventually(() => relay.v2SubmitCalls == 1);
      await session.waitForIdle();
      await session.synchronizeNow();

      expectRetirement('error');
    });

    test('authorization rejection logs the error cause', () async {
      relay.listGatewayError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 401,
      );
      await expectLater(session.synchronizeNow(), throwsStateError);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);

      expectRetirement('error');
    });

    test('account deletion logs the other cause', () async {
      relay.listGatewayError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );
      await session.synchronizeNow();

      expectRetirement('other');
    });
  });

  test('live Hermes traffic corrects a stale offline platform hint', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final monitor = ConnectivityMonitor(() async => NetworkStatus.offline);
    final statuses = <NetworkStatus>[];
    final subscription = monitor.stream.listen(statuses.add);
    addTearDown(() async {
      monitor.dispose();
      await subscription.cancel();
    });
    await monitor.refresh('startup');
    await Future<void>.delayed(Duration.zero);
    expect(statuses.last, NetworkStatus.offline);
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: _localDeviceId);
    await session.waitForIdle();
    expect(statuses.last, NetworkStatus.online);
    monitor.observe(NetworkStatus.offline);
    relay.pages.add(
      _page([_event(1, 'synthetic reply', 'hermes_to_app', 1001)]),
    );
    relay.sockets.single.controller.add('wake');
    await session.waitForIdle();
    await monitor.refresh('send');
    await Future<void>.delayed(Duration.zero);
    final snapshot = (await repository.loadGatewayDeliverySnapshot(
      'gateway-1',
    ))!;
    expect(snapshot.receiveCursor, 1);
    expect(statuses.last, NetworkStatus.online);
  });

  test('catch-up timeout reconnects without another synchronization', () async {
    final logs = captureServiceFailureLogs();
    final timers = _ManualTimers();
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      timerFactory: timers.call,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: _localDeviceId);
    await session.waitForIdle();
    relay.pageFailuresRemaining = 1;
    relay.sockets.single.controller.add('wake');
    await session.waitForIdle();
    expectServiceFailureLog(
      logs,
      event: LogEvents.syncHermesSessionTimedOut.id,
      source: 'hermes_relay_session',
    );
    expect(timers.active, hasLength(1));
    relay.pages.add(_page([_event(1, 'retry', 'hermes_to_app', 1001)]));
    timers.active.single.fire();
    await session.waitForIdle();
    final snapshot = (await repository.loadGatewayDeliverySnapshot(
      'gateway-1',
    ))!;
    expect(snapshot.receiveCursor, 1);
    expect(snapshot.acknowledgedCursor, 1);
    expect(relay.sockets, hasLength(2));
  });

  test(
    'initial attachment rescans events accepted before socket acceptance',
    () async {
      final relay = _FakeRelay();
      relay.afterOpen = () {
        relay.afterOpen = null;
        relay.pages.add(
          _page([_event(1, 'between HTTP and socket', 'hermes_to_app', 1001)]),
        );
      };
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      await session.waitForIdle();
      final snapshot = (await repository.loadGatewayDeliverySnapshot(
        'gateway-1',
      ))!;
      expect(snapshot.receiveCursor, 1);
      expect(snapshot.acknowledgedCursor, 1);
      expect(relay.sockets, hasLength(1));
      expect(
        relay.operations.where((op) => op == 'list-gateways'),
        hasLength(1),
      );
    },
  );

  test('pause during blocked resume leaves optional socket closed', () async {
    final blocked = _BlockingRepository(repository);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor());
    final session = HermesRelaySession(
      repository: blocked,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: _localDeviceId);
    await relay.sockets.single.controller.close();
    blocked.blockNextTopologyAfterCommit();
    final resumed = session.synchronizeNow();
    await blocked.topologyCommitted!.future;
    session.setLiveSuspended(true);
    blocked.releaseBlockedTopology();
    await resumed;
    await session.waitForIdle();
    expect(relay.sockets, hasLength(1));
    session.setLiveSuspended(false);
    await session.synchronizeNow();
    await session.waitForIdle();
    expect(relay.sockets, hasLength(2));
    final healthy = relay.sockets.last;
    await session.synchronizeNow();
    expect(relay.sockets, hasLength(2));
    expect(healthy.isClosed, isFalse);
  });

  test('versioned startup discovers and uses protocol v2', () async {
    final blockingRepository = _BlockingRepository(repository);
    final relay = _VersionedFakeRelay()
      ..onDiscover = () {
        expect(blockingRepository.recoverInterruptedCalls, 1);
      };
    final session = HermesRelaySession(
      repository: blockingRepository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');

    expect(relay.discoveryCalls, 1);
    expect(relay.v2RegistrationCalls, 1);
    expect(relay.operations, isNot(contains('register-device')));

    await session.synchronizeNow();
    expect(relay.discoveryCalls, 1);
  });

  test('versioned startup fails closed without recovery storage', () async {
    final relay = _VersionedFakeRelay();
    final session = HermesRelaySession(
      repository: _MissingRecoveryRepository(),
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await expectLater(
      session.start(localDeviceId: '11111111-1111-4111-8111-111111111111'),
      throwsStateError,
    );

    expect(relay.discoveryCalls, 1);
    expect(relay.operations, ['discover-v3']);
  });

  test('a negotiated v1 descriptor keeps the legacy runtime', () async {
    final relay = _VersionedFakeRelay(
      descriptor: HermesRelayProtocolDescriptor.legacyV1(),
    );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');

    expect(relay.discoveryCalls, 1);
    expect(relay.v2RegistrationCalls, 0);
    expect(relay.operations, contains('register-device'));
    expect(relay.operations, isNot(contains('register-device-v2')));
  });

  test('v1 rejects a reply without turning it into plain text', () async {
    final relay = _VersionedFakeRelay(
      descriptor: HermesRelayProtocolDescriptor.legacyV1(),
    )..enqueueSubmitEcho = false;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final target = await _seedReplyTarget(repository, db);

    final reply = await repository.queueReply(
      conversationId: target.conversationId,
      targetLocalMessageId: target.localMessageId,
      text: 'must stay a reply',
    );
    await session.waitForIdle();
    final ordinary = await repository.queueText(
      conversationId: target.conversationId,
      text: 'ordinary v1 text',
    );
    await _eventually(() => relay.submittedIds.length == 1);
    await session.waitForIdle();

    expect(relay.submittedIds, [ordinary.clientMessageId]);
    expect(relay.richReplyCalls, 0);
    expect(relay.v2SubmitCalls, 0);
    final delivery = await repository
        .watchConversationDelivery(target.conversationId)
        .first;
    expect(
      delivery.messages[reply.localMessageId]?.reasonCode,
      HermesOutboxReasonCode.remoteRejected,
    );
  });

  test('base v2 rejects a reply but still sends ordinary text', () async {
    final relay = _VersionedFakeRelay()..enqueueSubmitEcho = false;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final target = await _seedReplyTarget(repository, db);

    final reply = await repository.queueReply(
      conversationId: target.conversationId,
      targetLocalMessageId: target.localMessageId,
      text: 'must stay a reply',
    );
    await session.waitForIdle();
    final ordinary = await repository.queueText(
      conversationId: target.conversationId,
      text: 'ordinary v2 text',
    );
    await _eventually(() => relay.v2SubmitCalls == 1);
    await session.waitForIdle();

    expect(relay.v2SubmittedClientMessageIds, [ordinary.clientMessageId]);
    expect(relay.richReplyCalls, 0);
    final delivery = await repository
        .watchConversationDelivery(target.conversationId)
        .first;
    expect(
      delivery.messages[reply.localMessageId]?.reasonCode,
      HermesOutboxReasonCode.remoteRejected,
    );
  });

  for (final discoveryFailure in [
    (
      name: 'server failure',
      error: const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 503,
      ),
    ),
    (
      name: 'timeout',
      error: const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      ),
    ),
    (
      name: 'malformed response',
      error: const HermesRelayWireException(
        HermesRelayWireFailure.invalidShape,
      ),
    ),
  ]) {
    test('${discoveryFailure.name} never falls back to v1', () async {
      final relay = _VersionedFakeRelay()
        ..discoveryError = discoveryFailure.error;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await expectLater(
        session.start(localDeviceId: '11111111-1111-4111-8111-111111111111'),
        throwsA(same(discoveryFailure.error)),
      );

      expect(relay.operations, ['discover-v3']);
    });
  }

  test('discovery HTTP 403 retires Hermes without v1 fallback', () async {
    var authorizationDepartures = 0;
    final relay = _VersionedFakeRelay()
      ..discoveryError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 403,
      );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      onAuthorizationRejected: () => authorizationDepartures++,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    await session.waitForIdle();

    expect(authorizationDepartures, 1);
    expect(relay.operations, ['discover-v3']);
  });

  test('discovery account deletion reaches the account callback', () async {
    var accountDepartures = 0;
    final relay = _VersionedFakeRelay()
      ..discoveryError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      onAccountDeleting: () => accountDepartures++,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    await session.waitForIdle();

    expect(accountDepartures, 1);
    expect(relay.operations, ['discover-v3']);
  });

  test(
    'v2 adoption waits through claim and lets held HTTP settle as sent',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..blockNextClaimAfterCommit();
      final relay = _VersionedFakeRelay()..blockNextV2Submit();
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      final queued = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'claim and HTTP stay owned',
      );
      await blockingRepository.claimCommitted!.future;

      final synchronization = session.synchronizeNow();
      await Future<void>.delayed(Duration.zero);
      expect(relay.v2RegistrationCalls, 1);
      expect(relay.v2SubmitCalls, 0);

      blockingRepository.releaseBlockedClaim();
      await relay.v2SubmitEntered!.future;
      await synchronization;
      expect(relay.v2RegistrationCalls, 2);
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.attempting,
      );

      relay.releaseV2Submit();
      await session.waitForIdle();
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await db.select(db.messages).get())
            .singleWhere((message) => message.id == queued.localMessageId)
            .status,
        MessageStatus.sent,
      );
    },
  );

  for (final malformedRegistration in [false, true]) {
    test('running ${malformedRegistration ? 'malformed' : 'same-generation'} '
        'recovery fences a waiting outbox claim', () async {
      final blockingRepository = _BlockingRepository(repository);
      final relay = _VersionedFakeRelay();
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(() async {
        relay.releaseV2Registration();
        relay.releaseV2Page();
        relay.releaseV2Acknowledgement();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      await session.waitForIdle();

      relay.v2PageResults.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          code: HermesRelayErrorCode.deviceGenerationMismatch,
        ),
      );
      relay.blockNextV2Registration();
      relay.sockets.single.controller.add({'type': 'event'});
      await relay.v2RegistrationEntered!.future;
      if (malformedRegistration) {
        relay.registeredDeviceId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
      }
      final claimsBeforeFailure = blockingRepository.claimCalls;
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      await repository.queueText(
        conversationId: channel.conversationId,
        text: 'must remain queued after failed recovery',
      );
      await Future<void>.delayed(Duration.zero);
      expect(blockingRepository.claimCalls, claimsBeforeFailure);

      relay.releaseV2Registration();
      await session.waitForIdle();

      expect(blockingRepository.claimCalls, claimsBeforeFailure);
      expect(relay.v2SubmitCalls, 0);
      // Startup now includes one post-acceptance scan before this wake.
      expect(relay.v2PageCalls, 3);
      final outbox = await db.select(db.hermesOutboxItems).getSingle();
      expect(outbox.state, HermesOutboxState.queued);
      expect(outbox.retryCount, 0);
    });
  }

  test(
    'running new generation closes old life before catch-up push and send',
    () async {
      final blockingRepository = _BlockingRepository(repository);
      final relay = _VersionedFakeRelay();
      relay.gateways.add(
        const HermesRelayGateway(gatewayId: 'gateway-2', active: true),
      );
      relay.channelsByGateway['gateway-2'] = [
        const HermesRelayChannel(
          gatewayId: 'gateway-2',
          channelId: 'channel-2',
          displayName: 'Healthy helper',
          archived: false,
        ),
      ];
      relay.deviceGenerationByGateway['gateway-2'] =
          '44444444-4444-4444-8444-444444444444';
      final push = _PushSource(
        const HermesPushToken(HermesPushProvider.fcm, 'initial-token'),
      );
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(() async {
        relay.releaseV2Registration();
        relay.releaseV2Page();
        relay.releaseV2Acknowledgement();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        pushTokenSource: push,
      );
      await session.waitForIdle();
      expect(relay.sockets, hasLength(2));

      relay.v2PageResults.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          code: HermesRelayErrorCode.deviceGenerationMismatch,
        ),
      );
      relay.deviceGenerationByGateway['gateway-1'] =
          '33333333-3333-4333-8333-333333333333';
      relay.blockNextV2Registration();
      final firstGatewaySocket =
          relay.sockets[relay.openedGatewayIds.indexOf('gateway-1')];
      firstGatewaySocket.controller.add({'type': 'event'});
      await relay.v2RegistrationEntered!.future;
      expect(firstGatewaySocket.isClosed, isTrue);

      push.changes.add(
        const HermesPushToken(HermesPushProvider.fcm, 'new-token'),
      );
      final channels = await db.select(db.hermesChannelBindings).get();
      final healthyChannel = channels.singleWhere(
        (channel) => channel.channelId == 'channel-2',
      );
      await repository.queueText(
        conversationId: healthyChannel.conversationId,
        text: 'healthy gateway keeps moving',
      );
      await _eventually(
        () => relay.v2SubmittedGatewayIds.contains('gateway-2'),
      );
      await _eventually(
        () => relay.putRequests.any(
          (request) =>
              request.gatewayId == 'gateway-2' &&
              request.token.value == 'new-token',
        ),
      );
      expect(
        relay.putRequests.where(
          (request) =>
              request.gatewayId == 'gateway-1' &&
              request.token.value == 'new-token',
        ),
        isEmpty,
      );

      final blockedChannel = channels.singleWhere(
        (channel) => channel.channelId == 'channel-1',
      );
      final gatewayOneClaimsBefore = blockingRepository.claimCalls;
      await repository.queueText(
        conversationId: blockedChannel.conversationId,
        text: 'wait for the new generation',
      );
      relay.v2PageResults.add(
        _v2EventsPage(
          gatewayId: 'gateway-1',
          generation: '33333333-3333-4333-8333-333333333333',
          afterCursor: 0,
          throughCursor: 1,
        ),
      );
      relay.blockNextV2Page();
      relay.blockNextV2Acknowledgement();
      relay.releaseV2Registration();
      await relay.v2PageEntered!.future;

      expect(firstGatewaySocket.isClosed, isTrue);
      expect(blockingRepository.claimCalls, gatewayOneClaimsBefore);
      expect(
        relay.putRequests.where(
          (request) =>
              request.gatewayId == 'gateway-1' &&
              request.token.value == 'new-token',
        ),
        isEmpty,
      );
      relay.releaseV2Page();
      await relay.v2AcknowledgementEntered!.future;
      expect(blockingRepository.claimCalls, gatewayOneClaimsBefore);
      expect(relay.v2SubmittedGatewayIds, isNot(contains('gateway-1')));

      relay.releaseV2Acknowledgement();
      await session.waitForIdle();

      expect(relay.openedGatewayIds, ['gateway-1', 'gateway-2', 'gateway-1']);
      expect(relay.sockets, hasLength(3));
      expect(relay.sockets[0].isClosed, isTrue);
      expect(relay.sockets[1].isClosed, isFalse);
      expect(relay.sockets[2].isClosed, isFalse);
      expect(
        relay.putRequests.where(
          (request) =>
              request.gatewayId == 'gateway-1' &&
              request.token.value == 'new-token',
        ),
        hasLength(1),
      );
      expect(relay.v2SubmittedGatewayIds, contains('gateway-1'));
      expect(
        relay.operations.indexOf('ack-v2-gateway-1-1'),
        lessThan(relay.operations.lastIndexOf('open-live')),
      );
    },
  );

  for (final recoveryPath in [
    'live mismatch',
    'topology refresh',
    'reconnect',
  ]) {
    test(
      '$recoveryPath new generation keeps push independent of messages',
      () async {
        final blockingRepository = _BlockingRepository(repository);
        final relay = _VersionedFakeRelay();
        final push = _PushSource(
          const HermesPushToken(HermesPushProvider.fcm, 'initial-token'),
        );
        final session = HermesRelaySession(
          repository: blockingRepository,
          relay: relay,
          identityGuard: guard,
          reconnectDelays: const [Duration.zero],
          pushRetryDelays: const [Duration.zero],
        );
        addTearDown(() async {
          relay.releaseBlockedPut();
          relay.releaseV2Registration();
          relay.releaseV2Page();
          relay.releaseV2Acknowledgement();
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        });
        await session.start(
          localDeviceId: '11111111-1111-4111-8111-111111111111',
          pushTokenSource: push,
        );
        await session.waitForIdle();
        final firstSocket = relay.sockets.single;
        final claimsBeforeRecovery = blockingRepository.claimCalls;
        final submitsBeforeRecovery = relay.v2SubmitCalls;

        relay.deviceGenerationByGateway['gateway-1'] =
            '33333333-3333-4333-8333-333333333333';
        relay.blockNextV2Registration();
        Future<void>? topologyRefresh;
        if (recoveryPath == 'live mismatch') {
          relay.v2PageResults.add(
            const HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              code: HermesRelayErrorCode.deviceGenerationMismatch,
            ),
          );
          firstSocket.controller.add({'type': 'event'});
        } else if (recoveryPath == 'topology refresh') {
          topologyRefresh = session.synchronizeNow();
        } else {
          await firstSocket.controller.close();
        }
        await relay.v2RegistrationEntered!.future;
        expect(firstSocket.isClosed, isTrue);

        push.changes.add(
          const HermesPushToken(HermesPushProvider.fcm, 'latest-token'),
        );
        final channel = await db.select(db.hermesChannelBindings).getSingle();
        await repository.queueText(
          conversationId: channel.conversationId,
          text: 'send while replacement push is held',
        );
        relay.v2PageResults.add(
          _v2EventsPage(
            gatewayId: 'gateway-1',
            generation: '33333333-3333-4333-8333-333333333333',
            afterCursor: 0,
            throughCursor: 1,
          ),
        );
        relay.blockNextV2Page();
        relay.blockNextV2Acknowledgement();
        relay.releaseV2Registration();
        await relay.v2PageEntered!.future;

        expect(blockingRepository.claimCalls, claimsBeforeRecovery);
        expect(relay.v2SubmitCalls, submitsBeforeRecovery);
        expect(
          relay.putRequests.where(
            (request) => request.token.value == 'latest-token',
          ),
          isEmpty,
        );

        relay.releaseV2Page();
        await relay.v2AcknowledgementEntered!.future;
        expect(blockingRepository.claimCalls, claimsBeforeRecovery);
        expect(relay.v2SubmitCalls, submitsBeforeRecovery);
        expect(
          relay.putRequests.where(
            (request) => request.token.value == 'latest-token',
          ),
          isEmpty,
        );

        relay.blockNextPut();
        relay.putPushFailuresRemaining = 1;
        relay.releaseV2Acknowledgement();
        await relay.putBlockEntered!.future;
        await _eventually(() => relay.sockets.length == 2);
        final replacementSocket = relay.sockets.last;
        expect(firstSocket.isClosed, isTrue);
        expect(replacementSocket.isClosed, isFalse);
        expect(
          (await repository.loadGatewayRecovery('gateway-1'))!.deviceGeneration,
          '33333333-3333-4333-8333-333333333333',
        );

        relay.v2PageResults.add(
          _v2EventsPage(
            gatewayId: 'gateway-1',
            generation: '33333333-3333-4333-8333-333333333333',
            afterCursor: 1,
            throughCursor: 2,
          ),
        );
        replacementSocket.controller.add({'type': 'event'});

        await _eventually(
          () =>
              relay.v2SubmitCalls > submitsBeforeRecovery &&
              relay.v2AcknowledgedCursors.contains(2),
        );
        expect(
          (await db.select(db.messages).get()).map(
            (message) => message.content,
          ),
          contains('repair event 2'),
        );
        expect(
          relay.putRequests.where(
            (request) => request.token.value == 'latest-token',
          ),
          hasLength(1),
        );

        relay.releaseBlockedPut();
        await _eventually(
          () =>
              relay.putRequests
                  .where((request) => request.token.value == 'latest-token')
                  .length ==
              2,
        );
        if (topologyRefresh != null) await topologyRefresh;
        await session.waitForIdle();

        expect(relay.serverPushTokens['gateway-1']?.value, 'latest-token');
        expect(relay.sockets, hasLength(2));
        expect(relay.sockets.first.isClosed, isTrue);
        expect(relay.sockets.last.isClosed, isFalse);
      },
    );
  }

  test('held old push does not block new generation recovery', () async {
    final relay = _VersionedFakeRelay();
    final push = _PushSource(
      const HermesPushToken(HermesPushProvider.fcm, 'initial-token'),
    );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      reconnectDelays: const [Duration.zero],
    );
    addTearDown(() async {
      relay.releaseBlockedPut();
      relay.releaseV2Registration();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      pushTokenSource: push,
    );
    await session.waitForIdle();

    relay.blockNextPut();
    push.changes.add(
      const HermesPushToken(HermesPushProvider.fcm, 'latest-token'),
    );
    await relay.putBlockEntered!.future;

    relay.v2PageResults.add(
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        code: HermesRelayErrorCode.deviceGenerationMismatch,
      ),
    );
    relay.deviceGenerationByGateway['gateway-1'] =
        '33333333-3333-4333-8333-333333333333';
    relay.blockNextV2Registration();
    relay.sockets.single.controller.add({'type': 'event'});

    await _eventually(() => relay.v2RegistrationCalls == 2);
    expect(relay.sockets.single.isClosed, isTrue);
    relay.releaseBlockedPut();
    relay.releaseV2Registration();
    await _eventually(
      () =>
          relay.sockets.length == 2 &&
          relay.putRequests
                  .where((request) => request.token.value == 'latest-token')
                  .length ==
              2,
    );
    await session.waitForIdle();

    expect(relay.putRequests.map((request) => request.token.value), [
      'initial-token',
      'latest-token',
      'latest-token',
    ]);
    expect(relay.serverPushTokens['gateway-1']?.value, 'latest-token');
  });

  test(
    'running generation change keeps an earlier HTTP result owned',
    () async {
      final relay = _VersionedFakeRelay()..blockNextV2Submit();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(() async {
        relay.releaseV2Submit();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      final queued = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'accepted after the new generation is ready',
      );
      await relay.v2SubmitEntered!.future;

      relay.v2PageResults.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          code: HermesRelayErrorCode.deviceGenerationMismatch,
        ),
      );
      relay.deviceGenerationByGateway['gateway-1'] =
          '33333333-3333-4333-8333-333333333333';
      relay.sockets.single.controller.add({'type': 'event'});
      await _eventually(() => relay.sockets.length == 2);

      expect(relay.sockets.first.isClosed, isTrue);
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.attempting,
      );
      expect(relay.v2SubmitCalls, 1);

      relay.releaseV2Submit();
      await session.waitForIdle();

      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await db.select(db.messages).get())
            .singleWhere((message) => message.id == queued.localMessageId)
            .status,
        MessageStatus.sent,
      );
      expect(relay.v2SubmitCalls, 1);
    },
  );

  test('dispose after repair commit cannot start a stale ACK', () async {
    await _seedV2Pending(repository, throughCursor: 2);
    final blockingRepository = _BlockingRepository(repository)
      ..blockNextRepairRealPageAfterCommit();
    final relay = _VersionedFakeRelay()
      ..v2AckErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          code: HermesRelayErrorCode.invalidAckCursor,
        ),
      )
      ..v2PageResults.add(
        _v2EventsPage(
          gatewayId: 'gateway-1',
          generation: '22222222-2222-4222-8222-222222222222',
          afterCursor: 0,
          throughCursor: 2,
        ),
      );
    final session = HermesRelaySession(
      repository: blockingRepository,
      relay: relay,
      identityGuard: guard,
    );
    final started = session.start(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
    );
    await blockingRepository.repairRealPageCommitted!.future;
    expect(relay.v2AcknowledgedCursors, [2]);

    final disposed = session.dispose(cause: HermesSocketRetireCause.lifecycle);
    await Future<void>.delayed(Duration.zero);
    blockingRepository.releaseBlockedRepairRealPage();
    await started;
    await disposed;

    expect(relay.v2AcknowledgedCursors, [2]);
    final snapshot = await repository.loadGatewayRecovery('gateway-1');
    expect(snapshot!.acknowledgedCursor, 0);
    expect(snapshot.pendingAckCursor, 2);
  });

  test('stale ACK failure cannot register under a retired gateway', () async {
    final relay = _VersionedFakeRelay()..blockNextV2Submit();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final channel = await db.select(db.hermesChannelBindings).getSingle();
    await repository.queueText(
      conversationId: channel.conversationId,
      text: 'in flight before retirement',
    );
    await relay.v2SubmitEntered!.future;

    relay.v2PageResults.add(
      _v2EventsPage(
        gatewayId: 'gateway-1',
        generation: '22222222-2222-4222-8222-222222222222',
        afterCursor: 0,
        throughCursor: 1,
      ),
    );
    relay.v2AckErrors.add(
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        code: HermesRelayErrorCode.deviceGenerationMismatch,
      ),
    );
    relay.blockNextV2Acknowledgement();
    relay.sockets.single.controller.add({'type': 'event'});
    await relay.v2AcknowledgementEntered!.future;
    expect(relay.v2RegistrationCalls, 1);

    relay.v2SubmitError = const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 409,
      code: HermesRelayErrorCode.accountDeleting,
    );
    relay.releaseV2Submit();
    await _eventually(() => relay.sockets.single.isClosed);
    expect(currentUser, 'account-one');
    relay.releaseV2Acknowledgement();
    await session.waitForIdle();

    expect(relay.v2RegistrationCalls, 1);
  });

  test(
    'missed wake is recovered by startup catch-up before remote ACK',
    () async {
      final relay = _FakeRelay()
        ..pages.addAll([
          _page([_event(1, 'other device', 'app_to_hermes', 1788244496123)]),
          _page([_event(2, 'Hermes reply', 'hermes_to_app', 1788244496456)]),
        ]);
      final push = _PushSource(
        const HermesPushToken(HermesPushProvider.fcm, 'initial-private-token'),
      );
      relay.onAcknowledge = (cursor) async {
        final snapshot = await repository.loadGatewayDeliverySnapshot(
          'gateway-1',
        );
        relay.cursorAtRemoteAck.add((
          snapshot!.receiveCursor,
          snapshot.acknowledgedCursor,
        ));
      };
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        pushTokenSource: push,
      );

      expect(relay.operations.take(4), [
        'list-gateways',
        'list-channels',
        'register-device',
        'page-0',
      ]);
      expect(
        relay.operations.indexOf('ack-2'),
        lessThan(relay.operations.indexOf('open-live')),
      );
      expect(relay.cursorAtRemoteAck, [(1, 0), (2, 1)]);
      final snapshot = await repository.loadGatewayDeliverySnapshot(
        'gateway-1',
      );
      expect((snapshot!.receiveCursor, snapshot.acknowledgedCursor), (2, 2));
      final messages = await (db.select(
        db.messages,
      )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
      expect(messages.map((message) => (message.content, message.role)), [
        ('other device', MessageRole.user),
        ('Hermes reply', MessageRole.assistant),
      ]);
      final bindings = await (db.select(
        db.hermesMessageBindings,
      )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
      expect(bindings.map((binding) => binding.relayCreatedAtMs), [
        1788244496123,
        1788244496456,
      ]);
      expect(messages.map((message) => message.createdAt.toUtc()), [
        DateTime.fromMillisecondsSinceEpoch(1788244496000, isUtc: true),
        DateTime.fromMillisecondsSinceEpoch(1788244496000, isUtc: true),
      ]);
      expect(relay.putTokens.single.value, 'initial-private-token');
    },
  );

  test(
    'targeted wake catch-up succeeds only after its cursor commits',
    () async {
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration(hours: 1)],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );

      relay.pageFailuresRemaining = 1;
      expect(
        await session.synchronizeGatewayThrough(
          gatewayId: 'gateway-1',
          cursor: 1,
        ),
        isFalse,
      );

      relay.pages.add(
        _page([_event(1, 'caught up after retry', 'hermes_to_app', 1001)]),
      );
      expect(
        await session.synchronizeGatewayThrough(
          gatewayId: 'gateway-1',
          cursor: 1,
        ),
        isTrue,
      );
      expect(
        (await repository.loadGatewayDeliverySnapshot(
          'gateway-1',
        ))!.receiveCursor,
        1,
      );
    },
  );

  test(
    'outbox wake retries one stable id and push changes replace then revoke',
    () async {
      var clock = DateTime.utc(2026, 9, 6, 12);
      repository = DriftHermesMessengerRepository(db, now: () => clock);
      final relay = _FakeRelay()..submitFailuresRemaining = 1;
      final push = _PushSource(
        const HermesPushToken(HermesPushProvider.fcm, 'first-private-token'),
      );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration(hours: 1)],
        outboxRetryDelays: const [Duration(seconds: 1)],
        now: () => clock,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        pushTokenSource: push,
      );
      final channel = (await db.select(db.hermesChannelBindings).get()).single;
      await repository.queueText(
        conversationId: channel.conversationId,
        text: 'stable retry text',
      );
      await session.waitForIdle();
      expect(relay.submittedIds, hasLength(1));
      clock = clock.add(const Duration(seconds: 1));
      await session.synchronizeNow();
      await session.waitForIdle();
      expect(relay.submittedIds, hasLength(2));
      expect(relay.submittedIds.toSet(), hasLength(1));
      expect(
        (await repository.loadGatewayDeliverySnapshot(
          'gateway-1',
        ))!.pendingItems,
        isEmpty,
      );

      push.changes.add(
        HermesPushToken(HermesPushProvider.apns, List.filled(64, 'a').join()),
      );
      await Future<void>.delayed(Duration.zero);
      await session.synchronizeNow();
      expect(relay.putTokens.last.provider, HermesPushProvider.apns);
      push.changes.add(null);
      await Future<void>.delayed(Duration.zero);
      await session.synchronizeNow();
      expect(relay.deletePushCalls, 1);
    },
  );

  test(
    'a held channel does not block another channel or incoming catch-up',
    () async {
      final relay = _FakeRelay()..enqueueSubmitEcho = false;
      relay.channelsByGateway['gateway-1']!.add(
        const HermesRelayChannel(
          gatewayId: 'gateway-1',
          channelId: 'channel-2',
          displayName: 'Second helper',
          archived: false,
        ),
      );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration(hours: 1)],
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channels = await (db.select(
        db.hermesChannelBindings,
      )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
      relay.blockSubmitForChannel('channel-1');

      try {
        await repository.queueText(
          conversationId: channels[0].conversationId,
          text: 'held A',
        );
        await repository.queueText(
          conversationId: channels[1].conversationId,
          text: 'fast B',
        );
        await relay.submitBlockEntered!.future;

        relay.pages.add(
          _page([
            _event(
              1,
              'incoming while A is held',
              'hermes_to_app',
              1001,
              channelId: 'channel-2',
            ),
          ]),
        );
        await _eventually(
          () => relay.submittedChannelIds.contains('channel-2'),
        );
        await repository.queueText(
          conversationId: channels[1].conversationId,
          text: 'fast B2',
        );
        await _eventually(
          () =>
              relay.submittedChannelIds
                  .where((channelId) => channelId == 'channel-2')
                  .length ==
              2,
        );
        expect(
          await session
              .synchronizeGatewayThrough(gatewayId: 'gateway-1', cursor: 1)
              .timeout(const Duration(seconds: 1)),
          isTrue,
        );
        expect(
          (await db.select(db.messages).get()).map(
            (message) => message.content,
          ),
          contains('incoming while A is held'),
        );
      } finally {
        relay.releaseBlockedSubmit();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      }
    },
  );

  test(
    'outbox allows four HTTP calls and waits before claiming a fifth',
    () async {
      final relay = _FakeRelay()..enqueueSubmitEcho = false;
      for (var channel = 2; channel <= 5; channel++) {
        relay.channelsByGateway['gateway-1']!.add(
          HermesRelayChannel(
            gatewayId: 'gateway-1',
            channelId: 'channel-$channel',
            displayName: 'Helper $channel',
            archived: false,
          ),
        );
      }
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channels = await (db.select(
        db.hermesChannelBindings,
      )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
      relay.blockAllSubmits();
      try {
        for (final channel in channels) {
          await repository.queueText(
            conversationId: channel.conversationId,
            text: 'work for ${channel.channelId}',
          );
        }
        await _eventually(() => relay.blockedSubmitCount == 4);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(relay.submittedIds, hasLength(4));
        expect(
          (await db.select(db.hermesOutboxItems).get()).where(
            (item) => item.state == HermesOutboxState.attempting,
          ),
          hasLength(4),
        );
      } finally {
        relay.releaseAllBlockedSubmits();
      }
      await _eventually(() => relay.submittedIds.length == 5);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  test(
    'cancelled in-flight text keeps its one call while later text goes',
    () async {
      final relay = _FakeRelay()..enqueueSubmitEcho = false;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channel = (await db.select(db.hermesChannelBindings).get()).single;
      relay.blockSubmitForChannel('channel-1');
      final first = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'first may already be running',
      );
      await relay.submitBlockEntered!.future;
      await repository.cancelMessage(first.localMessageId);
      final second = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'second goes while the first is held',
      );
      // The independent second text reaches the relay before the first's
      // held call settles; the first row keeps its one live call.
      await _eventually(() => relay.submittedIds.length == 2);
      expect(relay.submittedIds, [
        first.clientMessageId,
        second.clientMessageId,
      ]);

      relay.releaseBlockedSubmit();
      await session.waitForIdle();
      expect(relay.submittedIds, [
        first.clientMessageId,
        second.clientMessageId,
      ]);
      final messages = await db.select(db.messages).get();
      for (final id in [first.localMessageId, second.localMessageId]) {
        expect(
          messages.singleWhere((message) => message.id == id).status,
          MessageStatus.sent,
        );
      }
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  // The transport timeout and a non-transport reachability error take
  // different catch paths in the pump; neither may park the gateway.
  for (final error in <Object>[
    const HermesRelayTransportException(HermesRelayTransportFailure.timedOut),
    TimeoutException('held submit'),
  ]) {
    test('late ${error.runtimeType} of a cancelled held text '
        'does not park its gateway', () async {
      final relay = _FakeRelay()..enqueueSubmitEcho = false;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channel = (await db.select(db.hermesChannelBindings).get()).single;
      relay.blockSubmitForChannel('channel-1');
      final first = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'first times out after its cancel',
      );
      await relay.submitBlockEntered!.future;
      await repository.cancelMessage(first.localMessageId);
      final second = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'second is accepted while the first is held',
      );
      await _eventually(() => relay.submittedIds.length == 2);
      relay.nextSubmitFailure = error;
      relay.releaseBlockedSubmit();
      await session.waitForIdle();
      expect(relay.nextSubmitFailure, null);

      // The stale failure neither parks the gateway nor needs a reconnect.
      final third = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'third goes without a reconnect',
      );
      await _eventually(() => relay.submittedIds.length == 3);
      await session.waitForIdle();
      expect(relay.submittedIds, [
        first.clientMessageId,
        second.clientMessageId,
        third.clientMessageId,
      ]);
      final messages = await db.select(db.messages).get();
      expect(
        messages
            .singleWhere((message) => message.id == first.localMessageId)
            .status,
        isNot(MessageStatus.sent),
      );
      for (final id in [second.localMessageId, third.localMessageId]) {
        expect(
          messages.singleWhere((message) => message.id == id).status,
          MessageStatus.sent,
        );
      }
      // Only the cancelled row remains, still cancelled at its own fence.
      final remaining = (await db.select(db.hermesOutboxItems).get()).single;
      expect(remaining.state, HermesOutboxState.cancelled);
      expect(remaining.attemptFence, 2);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
  }

  test(
    'archiving during an HTTP call fences failure but a receipt still wins',
    () async {
      final relay = _FakeRelay()..enqueueSubmitEcho = false;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channel = (await db.select(db.hermesChannelBindings).get()).single;
      relay.blockSubmitForChannel('channel-1');
      final queued = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'may finish while archived',
      );
      await relay.submitBlockEntered!.future;
      try {
        relay.channelsByGateway['gateway-1']![0] = const HermesRelayChannel(
          gatewayId: 'gateway-1',
          channelId: 'channel-1',
          displayName: 'Helper',
          archived: true,
        );
        await session.synchronizeNow();
        expect(
          (await db.select(db.hermesOutboxItems).getSingle()).state,
          HermesOutboxState.failed,
        );
      } finally {
        relay.releaseBlockedSubmit();
      }
      await session.waitForIdle();
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await db.select(db.messages).get())
            .singleWhere((message) => message.id == queued.localMessageId)
            .status,
        MessageStatus.sent,
      );
      expect(
        (await db.select(db.hermesChannelBindings).getSingle()).availability,
        HermesChannelAvailability.archived,
      );
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  for (final failure in const [
    HermesRelayTransportException(HermesRelayTransportFailure.timedOut),
    HermesRelayTransportException(
      HermesRelayTransportFailure.networkUnavailable,
    ),
    HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 503,
    ),
  ]) {
    test(
      'identity loss fences held ${failure.failure.name} submit failure',
      () async {
        final relay = _FakeRelay()..enqueueSubmitEcho = false;
        final session = HermesRelaySession(
          repository: repository,
          relay: relay,
          identityGuard: guard,
        );
        await session.start(
          localDeviceId: '11111111-1111-4111-8111-111111111111',
        );
        final channel =
            (await db.select(db.hermesChannelBindings).get()).single;
        relay.blockSubmitForChannel('channel-1');
        await repository.queueText(
          conversationId: channel.conversationId,
          text: 'old owner must not write failure state',
        );
        await relay.submitBlockEntered!.future;
        relay.submitError = failure;
        currentUser = 'account-two';
        relay.releaseBlockedSubmit();

        await session.waitForIdle();

        expect(
          (await db.select(db.hermesOutboxItems).getSingle()).state,
          HermesOutboxState.attempting,
        );
        expect(relay.sockets.single.isClosed, isTrue);
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      },
    );
  }

  test('identity loss fences a held authorization callback', () async {
    var authorizationDepartures = 0;
    final relay = _FakeRelay()..enqueueSubmitEcho = false;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      onAuthorizationRejected: () => authorizationDepartures++,
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final channel = (await db.select(db.hermesChannelBindings).get()).single;
    relay.blockSubmitForChannel('channel-1');
    await repository.queueText(
      conversationId: channel.conversationId,
      text: 'old owner must not fence the new owner',
    );
    await relay.submitBlockEntered!.future;
    relay.submitError = const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 401,
    );
    currentUser = 'account-two';
    relay.releaseBlockedSubmit();

    await session.waitForIdle();

    expect(authorizationDepartures, 0);
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.attempting,
    );
    expect(relay.sockets.single.isClosed, isTrue);
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
  });

  test(
    '404 fences same-channel siblings before failed topology repair',
    () async {
      final relay = _FakeRelay()..enqueueSubmitEcho = false;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channel = (await db.select(db.hermesChannelBindings).get()).single;
      relay.blockSubmitForChannel('channel-1');
      await repository.queueText(
        conversationId: channel.conversationId,
        text: 'lost channel head',
      );
      await relay.submitBlockEntered!.future;
      await repository.queueText(
        conversationId: channel.conversationId,
        text: 'lost channel sibling',
      );
      relay.submitError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 404,
      );
      relay.channelListFailureGatewayId = 'gateway-1';
      relay.releaseBlockedSubmit();

      await _eventually(() => relay.submittedIds.isNotEmpty);
      await session.waitForIdle();

      expect(relay.submittedIds, hasLength(1));
      expect(
        (await db.select(db.hermesChannelBindings).getSingle()).availability,
        HermesChannelAvailability.missing,
      );
      expect(
        (await db.select(db.hermesOutboxItems).get()).map((item) => item.state),
        everyElement(HermesOutboxState.failed),
      );
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  test('account deletion retires every gateway for the account', () async {
    final relay = _FakeRelay()
      ..enqueueSubmitEcho = false
      ..submitError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );
    relay.gateways.add(
      const HermesRelayGateway(gatewayId: 'gateway-2', active: true),
    );
    relay.channelsByGateway['gateway-2'] = [
      const HermesRelayChannel(
        gatewayId: 'gateway-2',
        channelId: 'channel-2',
        displayName: 'Independent helper',
        archived: false,
      ),
    ];
    relay.deviceCreatedAtByGateway['gateway-2'] = 1;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final channel = (await db.select(db.hermesChannelBindings).get())
        .singleWhere((row) => row.channelId == 'channel-1');
    await repository.queueText(
      conversationId: channel.conversationId,
      text: 'gateway is being removed',
    );

    await session.waitForIdle();

    expect(currentUser, 'account-one');
    final gateways = await db.select(db.hermesGatewayAccounts).get();
    expect(
      gateways
          .singleWhere((gateway) => gateway.gatewayId == 'gateway-1')
          .availability,
      HermesGatewayAvailability.unavailable,
    );
    expect(
      gateways
          .singleWhere((gateway) => gateway.gatewayId == 'gateway-2')
          .availability,
      HermesGatewayAvailability.unavailable,
    );
    final item = await db.select(db.hermesOutboxItems).getSingle();
    expect(item.state, HermesOutboxState.failed);
    expect(item.reasonCode, HermesOutboxReasonCode.accountDeleting);
    final firstSocket =
        relay.sockets[relay.openedGatewayIds.indexOf('gateway-1')];
    final secondSocket =
        relay.sockets[relay.openedGatewayIds.indexOf('gateway-2')];
    expect(firstSocket.isClosed, isTrue);
    expect(secondSocket.isClosed, isTrue);
    final socketCount = relay.sockets.length;
    await session.synchronizeNow();
    expect(relay.sockets, hasLength(socketCount));
    expect(relay.sockets.every((socket) => socket.isClosed), isTrue);
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
  });

  test(
    'account deletion still retires a gateway after the held row is canceled',
    () async {
      final relay = _FakeRelay()..enqueueSubmitEcho = false;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channel = (await db.select(db.hermesChannelBindings).get()).single;
      relay.blockSubmitForChannel('channel-1');
      final queued = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'canceled while the account is being removed',
      );
      await relay.submitBlockEntered!.future;
      await repository.cancelMessage(queued.localMessageId);
      relay.submitError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );
      relay.releaseBlockedSubmit();

      await session.waitForIdle();

      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.unavailable,
      );
      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.cancelled);
      expect(item.reasonCode, HermesOutboxReasonCode.userStoppedRetrying);
      expect(relay.sockets.single.isClosed, isTrue);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  test(
    'receive account deletion waits for a completed claim and HTTP start',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..blockNextClaimAfterCommit();
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      final queued = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'claimed before terminal receive loss',
      );
      await blockingRepository.claimCommitted!.future;

      relay.pageError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );
      relay.sockets.single.controller.add({'type': 'event'});
      await Future<void>.delayed(Duration.zero);
      expect(relay.submittedIds, isEmpty);
      blockingRepository.releaseBlockedClaim();
      await repository
          .watchConversationDelivery(channel.conversationId)
          .firstWhere(
            (delivery) =>
                delivery.availability ==
                HermesConversationAvailability.unavailable,
          );
      await session.waitForIdle();

      expect(relay.submittedIds, [queued.clientMessageId]);
      final binding = await db.select(db.hermesMessageBindings).getSingle();
      expect(binding.clientMessageId, queued.clientMessageId);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await db.select(db.messages).getSingle()).status,
        MessageStatus.sent,
      );
    },
  );

  test(
    'gateway-list account deletion fences a committed claim before HTTP',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..blockNextClaimAfterCommit();
      final relay = _FakeRelay()..markNextGatewayListTerminalReturn();
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      await repository.bindChannel(
        gatewayId: 'saved-gateway',
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: 'saved-channel',
        displayName: 'Saved helper',
      );
      final channel = (await db.select(db.hermesChannelBindings).get())
          .singleWhere((binding) => binding.channelId == 'channel-1');
      final queued = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'claimed before terminal account loss',
      );
      await blockingRepository.claimCommitted!.future;

      relay.listGatewayError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );
      final synchronization = session.synchronizeNow();
      await relay.gatewayListTerminalReturned!.future;
      expect(relay.submittedIds, isEmpty);
      blockingRepository.releaseBlockedClaim();
      await synchronization;
      await session.waitForIdle();

      expect(relay.submittedIds, isEmpty);
      expect(relay.openedGatewayIds, ['gateway-1']);
      final gateways = await db.select(db.hermesGatewayAccounts).get();
      expect(
        gateways.map((gateway) => gateway.availability),
        everyElement(HermesGatewayAvailability.unavailable),
      );
      expect(
        gateways.map((gateway) => gateway.gatewayId),
        contains('saved-gateway'),
      );
      final outbox = await db.select(db.hermesOutboxItems).getSingle();
      expect(outbox.state, HermesOutboxState.failed);
      expect(outbox.reasonCode, HermesOutboxReasonCode.accountDeleting);
      expect(
        (await db.select(db.hermesMessageBindings).get())
            .singleWhere(
              (binding) => binding.localMessageId == queued.localMessageId,
            )
            .clientMessageId,
        queued.clientMessageId,
      );
    },
  );

  test(
    'channel-list account deletion fences a committed claim before HTTP',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..blockNextClaimAfterCommit();
      final relay = _FakeRelay()..markNextChannelListTerminalReturn();
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      await repository.queueText(
        conversationId: channel.conversationId,
        text: 'claimed before terminal channel-list loss',
      );
      await blockingRepository.claimCommitted!.future;

      relay.listChannelError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );
      final synchronization = session.synchronizeNow();
      await relay.channelListTerminalReturned!.future;
      expect(relay.submittedIds, isEmpty);
      blockingRepository.releaseBlockedClaim();
      await synchronization;
      await session.waitForIdle();

      expect(relay.submittedIds, isEmpty);
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.unavailable,
      );
      final outbox = await db.select(db.hermesOutboxItems).getSingle();
      expect(outbox.state, HermesOutboxState.failed);
      expect(outbox.reasonCode, HermesOutboxReasonCode.accountDeleting);
    },
  );

  test(
    'receive account deletion retires the gateway without retrying',
    () async {
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      relay.pageError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );
      relay.sockets.single.controller.add({'type': 'event'});

      await session.waitForIdle();

      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.unavailable,
      );
      expect(relay.sockets.single.isClosed, isTrue);
      final pageCalls = relay.pageCalls;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(relay.pageCalls, pageCalls);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  test(
    'ACK account deletion keeps received history and retires the gateway',
    () async {
      final relay = _FakeRelay()
        ..pages.add(
          _page([
            _event(1, 'saved before account deletion', 'hermes_to_app', 1001),
          ]),
        )
        ..ackError = const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 409,
          code: HermesRelayErrorCode.accountDeleting,
        );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );

      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      await session.waitForIdle();

      expect(
        (await db.select(db.messages).getSingle()).content,
        'saved before account deletion',
      );
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.unavailable,
      );
      expect(relay.sockets, isEmpty);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  test('push account deletion retires the affected gateway', () async {
    final relay = _FakeRelay()
      ..putPushError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );

    await session.start(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      pushTokenSource: _PushSource(
        const HermesPushToken(HermesPushProvider.fcm, 'private-token'),
      ),
    );
    await session.waitForIdle();

    expect(
      (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
      HermesGatewayAvailability.unavailable,
    );
    expect(relay.sockets.single.isClosed, isTrue);
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
  });

  test(
    'initial register account deletion persists an unavailable gateway',
    () async {
      final relay = _FakeRelay()
        ..registerError = const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 409,
          code: HermesRelayErrorCode.accountDeleting,
        );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );

      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      await session.waitForIdle();

      final gateway = await db.select(db.hermesGatewayAccounts).getSingle();
      expect(gateway.gatewayId, 'gateway-1');
      expect(gateway.availability, HermesGatewayAvailability.unavailable);
      expect(relay.sockets, isEmpty);
      await session.synchronizeNow();
      expect(relay.sockets, isEmpty);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  test(
    'channel-list account deletion saves an unstarted unavailable gateway',
    () async {
      final relay = _FakeRelay()
        ..listChannelError = const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 409,
          code: HermesRelayErrorCode.accountDeleting,
        );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );

      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      await session.waitForIdle();

      final gateway = await db.select(db.hermesGatewayAccounts).getSingle();
      expect(gateway.gatewayId, 'gateway-1');
      expect(gateway.availability, HermesGatewayAvailability.unavailable);
      expect(relay.sockets, isEmpty);
      final operationCount = relay.operations.length;
      await session.synchronizeNow();
      expect(relay.operations, hasLength(operationCount));
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  test('reconnect account deletion retires the affected gateway', () async {
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      reconnectDelays: const [Duration.zero],
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final conversationId =
        (await db.select(db.hermesChannelBindings).getSingle()).conversationId;
    relay.openError = const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 409,
      code: HermesRelayErrorCode.accountDeleting,
    );

    await relay.sockets.single.controller.close();
    await repository
        .watchConversationDelivery(conversationId)
        .firstWhere(
          (delivery) =>
              delivery.availability ==
              HermesConversationAvailability.unavailable,
        );
    await session.waitForIdle();

    expect(
      (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
      HermesGatewayAvailability.unavailable,
    );
    expect(relay.openedGatewayIds, hasLength(1));
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
  });

  test(
    'account deletion from the gateway list retires all saved gateways',
    () async {
      final relay = _FakeRelay();
      relay.gateways.add(
        const HermesRelayGateway(gatewayId: 'gateway-2', active: true),
      );
      relay.channelsByGateway['gateway-2'] = [
        const HermesRelayChannel(
          gatewayId: 'gateway-2',
          channelId: 'channel-2',
          displayName: 'Second helper',
          archived: false,
        ),
      ];
      relay.deviceCreatedAtByGateway['gateway-2'] = 1;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      relay.listGatewayError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );

      await session.synchronizeNow();
      await session.waitForIdle();

      expect(
        (await db.select(db.hermesGatewayAccounts).get()).map(
          (gateway) => gateway.availability,
        ),
        everyElement(HermesGatewayAvailability.unavailable),
      );
      expect(relay.sockets, everyElement(isA<_SessionSocket>()));
      expect(relay.sockets.every((socket) => socket.isClosed), isTrue);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  for (final loss in const [
    (
      name: '404',
      error: HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 404,
      ),
      availability: HermesChannelAvailability.missing,
      conversationAvailability: HermesConversationAvailability.missing,
    ),
    (
      name: 'archive',
      error: HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.channelArchived,
      ),
      availability: HermesChannelAvailability.archived,
      conversationAvailability: HermesConversationAvailability.archived,
    ),
  ]) {
    test(
      'a topology response started before ${loss.name} cannot restore the channel',
      () async {
        final relay = _FakeRelay()..enqueueSubmitEcho = false;
        final session = HermesRelaySession(
          repository: repository,
          relay: relay,
          identityGuard: guard,
        );
        await session.start(
          localDeviceId: '11111111-1111-4111-8111-111111111111',
        );
        final channel = await db.select(db.hermesChannelBindings).getSingle();
        relay.blockNextChannelList();
        final oldTopology = session.synchronizeNow();
        await relay.channelListBlockEntered!.future;

        relay.submitError = loss.error;
        await repository.queueText(
          conversationId: channel.conversationId,
          text: '${loss.name} must beat the old topology read',
        );
        await _eventually(() => relay.submittedIds.length == 1);
        await repository
            .watchConversationDelivery(channel.conversationId)
            .firstWhere(
              (delivery) =>
                  delivery.availability == loss.conversationAvailability,
            );

        relay.channelsByGateway['gateway-1'] =
            loss.availability == HermesChannelAvailability.archived
            ? const [
                HermesRelayChannel(
                  gatewayId: 'gateway-1',
                  channelId: 'channel-1',
                  displayName: 'Helper',
                  archived: true,
                ),
              ]
            : [];
        relay.releaseBlockedChannelList();
        await oldTopology;
        await session.waitForIdle();

        expect(
          (await db.select(db.hermesChannelBindings).getSingle()).availability,
          loss.availability,
        );
        expect(relay.submittedIds, hasLength(1));
        expect(relay.sockets.last.isClosed, isFalse);

        relay.channelsByGateway['gateway-1'] = [
          const HermesRelayChannel(
            gatewayId: 'gateway-1',
            channelId: 'channel-1',
            displayName: 'Helper',
            archived: false,
          ),
        ];
        relay.submitError = null;
        await session.synchronizeNow();
        final fresh = await repository.queueText(
          conversationId: channel.conversationId,
          text: 'fresh work after fresh topology',
        );
        await _eventually(() => relay.submittedIds.length == 2);
        expect(relay.submittedIds.last, fresh.clientMessageId);
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      },
    );
  }

  test('old topology cannot revive a gateway after account deletion', () async {
    final relay = _FakeRelay()..enqueueSubmitEcho = false;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final channel = await db.select(db.hermesChannelBindings).getSingle();
    relay.blockNextChannelList();
    final oldTopology = session.synchronizeNow();
    await relay.channelListBlockEntered!.future;
    relay.submitError = const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 409,
      code: HermesRelayErrorCode.accountDeleting,
    );
    await repository.queueText(
      conversationId: channel.conversationId,
      text: 'account deletion beats old topology',
    );
    await repository
        .watchConversationDelivery(channel.conversationId)
        .firstWhere(
          (delivery) =>
              delivery.availability ==
              HermesConversationAvailability.unavailable,
        );

    relay.releaseBlockedChannelList();
    await oldTopology;
    await session.waitForIdle();

    expect(
      (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
      HermesGatewayAvailability.unavailable,
    );
    expect(relay.submittedIds, hasLength(1));
    expect(relay.sockets.every((socket) => socket.isClosed), isTrue);
    await session.synchronizeNow();
    expect(relay.submittedIds, hasLength(1));
    expect(relay.sockets.every((socket) => socket.isClosed), isTrue);
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
  });

  test(
    'permanent submit rejection stops the old id but not later work',
    () async {
      final relay = _FakeRelay()
        ..enqueueSubmitEcho = false
        ..submitError = const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 422,
        );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channel = (await db.select(db.hermesChannelBindings).get()).single;
      final old = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'terminal old work',
      );
      await session.waitForIdle();
      final oldItem = await db.select(db.hermesOutboxItems).getSingle();
      expect(oldItem.state, HermesOutboxState.failed);
      await session.synchronizeNow();
      expect(relay.submittedIds, hasLength(1));

      relay.submitError = null;
      final fresh = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'later work proceeds',
      );
      await session.waitForIdle();
      expect(relay.submittedIds, hasLength(2));
      expect(relay.submittedIds.last, isNot(relay.submittedIds.first));
      expect(fresh.localMessageId, isNot(old.localMessageId));
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  test('401 fences Hermes ownership without signing out the account', () async {
    var authorizationDepartures = 0;
    final relay = _FakeRelay()
      ..enqueueSubmitEcho = false
      ..submitError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 401,
      );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      onAuthorizationRejected: () => authorizationDepartures++,
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final channel = (await db.select(db.hermesChannelBindings).get()).single;
    await repository.queueText(
      conversationId: channel.conversationId,
      text: 'auth-rejected work',
    );

    await _eventually(() => authorizationDepartures == 1);
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    expect(currentUser, 'account-one');
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.attempting,
    );
  });

  test(
    'receive HTTP 401 starts one Hermes departure without signing out',
    () async {
      var authorizationDepartures = 0;
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
        onAuthorizationRejected: () => authorizationDepartures++,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      relay.pageError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 401,
      );

      relay.sockets.single.controller.add({'type': 'event'});
      await _eventually(() => authorizationDepartures == 1);
      await session.waitForIdle();

      expect(currentUser, 'account-one');
      expect(relay.sockets.single.isClosed, isTrue);
      final pageCalls = relay.pageCalls;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(relay.pageCalls, pageCalls);
      expect(authorizationDepartures, 1);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  test('ACK HTTP 403 starts one Hermes departure without retrying', () async {
    await repository.bindChannel(
      gatewayId: 'gateway-1',
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      channelId: 'channel-1',
      displayName: 'Helper',
    );
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 1,
      events: [
        _event(
          1,
          'saved before rejected ACK',
          'hermes_to_app',
          1001,
        ).toRemoteEvent(),
      ],
    );
    var authorizationDepartures = 0;
    final relay = _FakeRelay()
      ..ackError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 403,
      );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      reconnectDelays: const [Duration.zero],
      onAuthorizationRejected: () => authorizationDepartures++,
    );

    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    await _eventually(() => authorizationDepartures == 1);
    await session.waitForIdle();

    expect(currentUser, 'account-one');
    expect(
      relay.operations.where((operation) => operation == 'ack-1'),
      hasLength(1),
    );
    expect(authorizationDepartures, 1);
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
  });

  test('push HTTP 401 starts one Hermes departure without retrying', () async {
    final pushLogs = _captureBreadcrumbs();
    var authorizationDepartures = 0;
    final relay = _FakeRelay()
      ..putPushError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 401,
      );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      pushRetryDelays: const [Duration.zero],
      onAuthorizationRejected: () => authorizationDepartures++,
    );

    await session.start(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      pushTokenSource: _PushSource(
        const HermesPushToken(HermesPushProvider.fcm, 'private-token'),
      ),
    );
    await _eventually(() => authorizationDepartures == 1);
    await session.waitForIdle();

    expect(currentUser, 'account-one');
    expect(relay.putTokens, hasLength(1));
    expect(authorizationDepartures, 1);
    expect(
      pushLogs.any((entry) => entry.event == LogEvents.apiHermesPushFailed.id),
      isTrue,
    );
    expect(pushLogs.toString(), isNot(contains('private-token')));
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
  });

  test(
    'reconnect HTTP 403 starts one Hermes departure without retrying',
    () async {
      var authorizationDepartures = 0;
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
        onAuthorizationRejected: () => authorizationDepartures++,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      relay.openError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 403,
      );

      await relay.sockets.single.controller.close();
      await _eventually(() => authorizationDepartures == 1);
      await session.waitForIdle();

      expect(currentUser, 'account-one');
      expect(relay.openedGatewayIds, hasLength(1));
      expect(authorizationDepartures, 1);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  test(
    'real client wrapped startup 401 starts one departure without a loop',
    () async {
      final rejectedSocket = _ClientReadyFailureSocket(
        WebSocketChannelException.from(
          const WebSocketException('synthetic startup rejection', 401),
        ),
      );
      final connector = _SequencedClientSocketConnector([rejectedSocket]);
      final dio = Dio();
      addTearDown(() => dio.close(force: true));
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: dio..httpClientAdapter = _SessionRelayAdapter(),
        auth: SessionClientAuth(),
        socketConnector: connector,
      );
      var authorizationDepartures = 0;
      final session = HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
        onAuthorizationRejected: () => authorizationDepartures++,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      await _eventually(() => authorizationDepartures == 1);
      await session.waitForIdle();

      expect(currentUser, 'account-one');
      expect(connector.connectCount, 1);
      expect(rejectedSocket.closeCount, 1);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(connector.connectCount, 1);
      expect(authorizationDepartures, 1);
    },
  );

  test(
    'real client wrapped reconnect 403 starts one departure without a loop',
    () async {
      final firstSocket = _SessionSocket();
      final rejectedSocket = _ClientReadyFailureSocket(
        WebSocketChannelException.from(
          const WebSocketException('synthetic reconnect rejection', 403),
        ),
      );
      final connector = _SequencedClientSocketConnector([
        firstSocket,
        rejectedSocket,
      ]);
      final dio = Dio();
      addTearDown(() => dio.close(force: true));
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: dio..httpClientAdapter = _SessionRelayAdapter(),
        auth: SessionClientAuth(),
        socketConnector: connector,
      );
      var authorizationDepartures = 0;
      final session = HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
        onAuthorizationRejected: () => authorizationDepartures++,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      expect(connector.connectCount, 1);

      await firstSocket.controller.close();
      await _eventually(() => authorizationDepartures == 1);
      await session.waitForIdle();

      expect(currentUser, 'account-one');
      expect(connector.connectCount, 2);
      expect(rejectedSocket.closeCount, 1);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(connector.connectCount, 2);
      expect(authorizationDepartures, 1);
    },
  );

  test(
    'real client wrapped reconnect 409 stays retryable and non-terminal',
    () async {
      final firstSocket = _SessionSocket();
      final rejectedSocket = _ClientReadyFailureSocket(
        WebSocketChannelException.from(
          const WebSocketException('synthetic reconnect rejection', 409),
        ),
      );
      final connector = _SequencedClientSocketConnector([
        firstSocket,
        rejectedSocket,
      ]);
      final dio = Dio();
      addTearDown(() => dio.close(force: true));
      final client = HermesRelayClient(
        baseUri: Uri.parse('https://relay.example.test'),
        dio: dio..httpClientAdapter = _SessionRelayAdapter(),
        auth: SessionClientAuth(),
        socketConnector: connector,
      );
      var authorizationDepartures = 0;
      var accountDepartures = 0;
      final session = HermesRelaySession(
        repository: repository,
        relay: client,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero, Duration(hours: 1)],
        onAuthorizationRejected: () => authorizationDepartures++,
        onAccountDeleting: () => accountDepartures++,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );

      await firstSocket.controller.close();
      await _eventually(() => connector.connectCount == 2);
      await session.waitForIdle();

      expect(authorizationDepartures, 0);
      expect(accountDepartures, 0);
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.available,
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(connector.connectCount, 2);
    },
  );

  test('topology HTTP 401 starts one Hermes departure', () async {
    var authorizationDepartures = 0;
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      onAuthorizationRejected: () => authorizationDepartures++,
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    relay.listGatewayError = const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 401,
    );

    await expectLater(session.synchronizeNow(), throwsStateError);
    await _eventually(() => authorizationDepartures == 1);
    await session.waitForIdle();

    expect(currentUser, 'account-one');
    expect(authorizationDepartures, 1);
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
  });

  test(
    'valid held receipt wins after receive reports account deletion',
    () async {
      final relay = _FakeRelay()..enqueueSubmitEcho = false;
      late final HermesRelaySession session;
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        onAccountDeleting: () => unawaited(
          session.dispose(cause: HermesSocketRetireCause.lifecycle),
        ),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      relay.blockSubmitForChannel('channel-1');
      final held = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'accepted before availability was lost',
      );
      await relay.submitBlockEntered!.future;
      final untouched = await repository.queueText(
        conversationId: channel.conversationId,
        text: 'must remain stopped',
      );
      relay.pageError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      );
      relay.sockets.single.controller.add({'type': 'event'});
      await repository
          .watchConversationDelivery(channel.conversationId)
          .firstWhere(
            (delivery) =>
                delivery.availability ==
                HermesConversationAvailability.unavailable,
          );
      relay.releaseBlockedSubmit();
      await session.waitForIdle();

      final messages = await db.select(db.messages).get();
      expect(
        messages
            .singleWhere((message) => message.id == held.localMessageId)
            .status,
        MessageStatus.sent,
      );
      expect(
        messages
            .singleWhere((message) => message.id == untouched.localMessageId)
            .status,
        MessageStatus.sending,
      );
      final remaining = await db.select(db.hermesOutboxItems).getSingle();
      final remainingBinding =
          await (db.select(db.hermesMessageBindings)..where(
                (binding) =>
                    binding.localMessageId.equals(untouched.localMessageId),
              ))
              .getSingle();
      expect(remaining.messageBindingId, remainingBinding.id);
      expect(remaining.state, HermesOutboxState.failed);
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.unavailable,
      );
      await expectLater(session.synchronizeNow(), throwsStateError);
      expect(relay.submittedIds, [held.clientMessageId]);
      expect(relay.sockets, hasLength(1));
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    },
  );

  test('auth loss blocks a late successful outbox write', () async {
    final relay = _FakeRelay()..enqueueSubmitEcho = false;
    late final HermesRelaySession session;
    session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      onAuthorizationRejected: () =>
          unawaited(session.dispose(cause: HermesSocketRetireCause.lifecycle)),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final channel = await db.select(db.hermesChannelBindings).getSingle();
    relay.blockSubmitForChannel('channel-1');
    final held = await repository.queueText(
      conversationId: channel.conversationId,
      text: 'auth loss must fence late success',
    );
    await relay.submitBlockEntered!.future;

    relay.pageError = const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 401,
    );
    relay.sockets.single.controller.add({'type': 'event'});
    await _eventually(() => relay.sockets.single.isClosed);
    relay.releaseBlockedSubmit();
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);

    expect(
      (await db.select(db.messages).get())
          .singleWhere((message) => message.id == held.localMessageId)
          .status,
      MessageStatus.sending,
    );
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.attempting,
    );
  });

  for (final terminalFirst in [true, false]) {
    test(
      '${terminalFirst ? 'terminal then auth' : 'auth then terminal'} blocks '
      'an already admitted successful outbox reply',
      () async {
        final relay = _MixedTerminalAuthRelay();
        var accountDepartures = 0;
        var authorizationDepartures = 0;
        late final HermesRelaySession session;
        session = HermesRelaySession(
          repository: repository,
          relay: relay,
          identityGuard: guard,
          onAccountDeleting: () {
            accountDepartures++;
            unawaited(
              session.dispose(cause: HermesSocketRetireCause.lifecycle),
            );
          },
          onAuthorizationRejected: () => authorizationDepartures++,
        );
        addTearDown(() async {
          relay.releaseAll();
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        });
        await session.start(
          localDeviceId: '11111111-1111-4111-8111-111111111111',
        );
        final channels = await db.select(db.hermesChannelBindings).get();
        final byChannelId = {
          for (final channel in channels) channel.channelId: channel,
        };
        final successful = await repository.queueText(
          conversationId: byChannelId['channel-success']!.conversationId,
          text: 'held success must stay fenced',
        );
        await repository.queueText(
          conversationId: byChannelId['channel-terminal']!.conversationId,
          text: 'terminal response',
        );
        await repository.queueText(
          conversationId: byChannelId['channel-auth']!.conversationId,
          text: 'authorization response',
        );
        await Future.wait([
          relay.successStarted.future,
          relay.terminalStarted.future,
          relay.authorizationStarted.future,
        ]);

        if (terminalFirst) {
          relay.releaseTerminal();
          await _eventually(() => accountDepartures == 1);
          relay.releaseAuthorization();
          await _eventually(() => authorizationDepartures == 1);
        } else {
          relay.releaseAuthorization();
          await _eventually(() => authorizationDepartures == 1);
          relay.releaseTerminal();
          await _eventually(() => accountDepartures == 1);
        }
        relay.releaseSuccess();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);

        expect(accountDepartures, 1);
        expect(authorizationDepartures, 1);
        expect(
          (await db.select(db.messages).get())
              .singleWhere((message) => message.id == successful.localMessageId)
              .status,
          MessageStatus.sending,
        );
        final successfulBinding =
            await (db.select(db.hermesMessageBindings)..where(
                  (binding) =>
                      binding.localMessageId.equals(successful.localMessageId),
                ))
                .getSingle();
        final successfulOutbox = (await db.select(db.hermesOutboxItems).get())
            .singleWhere(
              (item) => item.messageBindingId == successfulBinding.id,
            );
        expect(successfulOutbox.state, HermesOutboxState.failed);
        expect(
          successfulOutbox.reasonCode,
          HermesOutboxReasonCode.accountDeleting,
        );
      },
    );
  }

  test(
    'receive 403 after terminal fences an admitted successful reply',
    () async {
      final relay = _MixedTerminalAuthRelay();
      var accountDepartures = 0;
      var authorizationDepartures = 0;
      late final HermesRelaySession session;
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        onAccountDeleting: () {
          accountDepartures++;
          unawaited(session.dispose(cause: HermesSocketRetireCause.lifecycle));
        },
        onAuthorizationRejected: () {
          authorizationDepartures++;
        },
      );
      addTearDown(() async {
        relay.releaseAll();
        relay.releaseBlockedPage();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channels = await db.select(db.hermesChannelBindings).get();
      final byChannelId = {
        for (final channel in channels) channel.channelId: channel,
      };
      final successful = await repository.queueText(
        conversationId: byChannelId['channel-success']!.conversationId,
        text: 'receive auth must fence this success',
      );
      await repository.queueText(
        conversationId: byChannelId['channel-terminal']!.conversationId,
        text: 'terminal response',
      );
      await Future.wait([
        relay.successStarted.future,
        relay.terminalStarted.future,
      ]);
      relay.blockNextPage();
      relay.sockets.single.controller.add({'type': 'event'});
      await relay.pageBlockEntered!.future;

      relay.releaseTerminal();
      await _eventually(() => accountDepartures == 1);
      relay.pageErrorAfterBlock = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 403,
      );
      relay.releaseBlockedPage();
      try {
        await _eventually(() => authorizationDepartures == 1);
      } finally {
        relay.releaseSuccess();
      }
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);

      expect(authorizationDepartures, 1);
      expect(
        (await db.select(db.messages).get())
            .singleWhere((message) => message.id == successful.localMessageId)
            .status,
        MessageStatus.sending,
      );
    },
  );

  test('ACK 403 after terminal fences an admitted successful reply', () async {
    final relay = _MixedTerminalAuthRelay();
    final ackEntered = Completer<void>();
    final releaseAck = Completer<void>();
    var accountDepartures = 0;
    var authorizationDepartures = 0;
    late final HermesRelaySession session;
    session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      onAccountDeleting: () {
        accountDepartures++;
        unawaited(session.dispose(cause: HermesSocketRetireCause.lifecycle));
      },
      onAuthorizationRejected: () {
        authorizationDepartures++;
      },
    );
    addTearDown(() async {
      relay.releaseAll();
      if (!releaseAck.isCompleted) releaseAck.complete();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final channels = await db.select(db.hermesChannelBindings).get();
    final byChannelId = {
      for (final channel in channels) channel.channelId: channel,
    };
    final successful = await repository.queueText(
      conversationId: byChannelId['channel-success']!.conversationId,
      text: 'ACK auth must fence this success',
    );
    await repository.queueText(
      conversationId: byChannelId['channel-terminal']!.conversationId,
      text: 'terminal response',
    );
    await Future.wait([
      relay.successStarted.future,
      relay.terminalStarted.future,
    ]);
    relay.pages.add(
      _page([
        _event(
          1,
          'received before rejected ACK',
          'hermes_to_app',
          1001,
          channelId: 'channel-success',
        ),
      ]),
    );
    relay.onAcknowledge = (_) async {
      if (!ackEntered.isCompleted) ackEntered.complete();
      await releaseAck.future;
    };
    relay.sockets.single.controller.add({'type': 'event'});
    await ackEntered.future;

    relay.releaseTerminal();
    await _eventually(() => accountDepartures == 1);
    relay.ackErrorAfterBlock = const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 403,
    );
    releaseAck.complete();
    try {
      await _eventually(() => authorizationDepartures == 1);
    } finally {
      relay.releaseSuccess();
    }
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);

    expect(authorizationDepartures, 1);
    expect(
      (await db.select(db.messages).get())
          .singleWhere((message) => message.id == successful.localMessageId)
          .status,
      MessageStatus.sending,
    );
  });

  test('push 401 after terminal fences an admitted successful reply', () async {
    final relay = _MixedTerminalAuthRelay();
    final pushSource = _PushSource(null);
    var accountDepartures = 0;
    var authorizationDepartures = 0;
    late final HermesRelaySession session;
    session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      pushRetryDelays: const [Duration(hours: 1)],
      onAccountDeleting: () {
        accountDepartures++;
        unawaited(session.dispose(cause: HermesSocketRetireCause.lifecycle));
      },
      onAuthorizationRejected: () {
        authorizationDepartures++;
      },
    );
    addTearDown(() async {
      relay.releaseAll();
      relay.releaseBlockedPut();
      await pushSource.changes.close();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      pushTokenSource: pushSource,
    );
    await session.waitForIdle();
    final channels = await db.select(db.hermesChannelBindings).get();
    final byChannelId = {
      for (final channel in channels) channel.channelId: channel,
    };
    final successful = await repository.queueText(
      conversationId: byChannelId['channel-success']!.conversationId,
      text: 'push auth must fence this success',
    );
    await repository.queueText(
      conversationId: byChannelId['channel-terminal']!.conversationId,
      text: 'terminal response',
    );
    await Future.wait([
      relay.successStarted.future,
      relay.terminalStarted.future,
    ]);
    relay.blockNextPut();
    pushSource.changes.add(
      const HermesPushToken(HermesPushProvider.fcm, 'replacement-token'),
    );
    await relay.putBlockEntered!.future;

    relay.releaseTerminal();
    await _eventually(() => accountDepartures == 1);
    relay.putPushError = const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 401,
    );
    relay.releaseBlockedPut();
    try {
      await _eventually(() => authorizationDepartures == 1);
    } finally {
      relay.releaseSuccess();
    }
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);

    expect(authorizationDepartures, 1);
    expect(
      (await db.select(db.messages).get())
          .singleWhere((message) => message.id == successful.localMessageId)
          .status,
      MessageStatus.sending,
    );
  });

  test(
    'socket 403 admitted before terminal fences a successful reply',
    () async {
      final relay = _MixedTerminalAuthRelay();
      var accountDepartures = 0;
      var authorizationDepartures = 0;
      late final HermesRelaySession session;
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        onAccountDeleting: () {
          accountDepartures++;
          unawaited(session.dispose(cause: HermesSocketRetireCause.lifecycle));
        },
        onAuthorizationRejected: () {
          authorizationDepartures++;
        },
      );
      addTearDown(() async {
        relay.releaseAll();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channels = await db.select(db.hermesChannelBindings).get();
      final byChannelId = {
        for (final channel in channels) channel.channelId: channel,
      };
      final successful = await repository.queueText(
        conversationId: byChannelId['channel-success']!.conversationId,
        text: 'socket auth must fence this success',
      );
      await repository.queueText(
        conversationId: byChannelId['channel-terminal']!.conversationId,
        text: 'terminal response',
      );
      await Future.wait([
        relay.successStarted.future,
        relay.terminalStarted.future,
      ]);

      relay.sockets.single.controller.addError(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 403,
        ),
      );
      relay.releaseTerminal();
      await _eventually(() => accountDepartures == 1);
      try {
        await _eventually(() => authorizationDepartures == 1);
      } finally {
        relay.releaseSuccess();
      }
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);

      expect(authorizationDepartures, 1);
      expect(
        (await db.select(db.messages).get())
            .singleWhere((message) => message.id == successful.localMessageId)
            .status,
        MessageStatus.sending,
      );
    },
  );

  test(
    'reconnect 403 after terminal fences an admitted successful reply',
    () async {
      final relay = _MixedTerminalAuthRelay();
      var accountDepartures = 0;
      var authorizationDepartures = 0;
      late final HermesRelaySession session;
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
        onAccountDeleting: () {
          accountDepartures++;
          unawaited(session.dispose(cause: HermesSocketRetireCause.lifecycle));
        },
        onAuthorizationRejected: () {
          authorizationDepartures++;
        },
      );
      addTearDown(() async {
        relay.releaseAll();
        relay.releaseBlockedOpen();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channels = await db.select(db.hermesChannelBindings).get();
      final byChannelId = {
        for (final channel in channels) channel.channelId: channel,
      };
      final successful = await repository.queueText(
        conversationId: byChannelId['channel-success']!.conversationId,
        text: 'reconnect auth must fence this success',
      );
      await repository.queueText(
        conversationId: byChannelId['channel-terminal']!.conversationId,
        text: 'terminal response',
      );
      await Future.wait([
        relay.successStarted.future,
        relay.terminalStarted.future,
      ]);
      relay.blockNextOpen();
      await relay.sockets.single.controller.close();
      await relay.openBlockEntered!.future;

      relay.releaseTerminal();
      await _eventually(() => accountDepartures == 1);
      relay.openErrorAfterBlock = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 403,
      );
      relay.releaseBlockedOpen();
      try {
        await _eventually(() => authorizationDepartures == 1);
      } finally {
        relay.releaseSuccess();
      }
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);

      expect(authorizationDepartures, 1);
      expect(
        (await db.select(db.messages).get())
            .singleWhere((message) => message.id == successful.localMessageId)
            .status,
        MessageStatus.sending,
      );
    },
  );

  test(
    'topology 401 after terminal fences an admitted successful reply',
    () async {
      final relay = _MixedTerminalAuthRelay();
      var accountDepartures = 0;
      var authorizationDepartures = 0;
      late final HermesRelaySession session;
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        onAccountDeleting: () {
          accountDepartures++;
          unawaited(session.dispose(cause: HermesSocketRetireCause.lifecycle));
        },
        onAuthorizationRejected: () {
          authorizationDepartures++;
        },
      );
      addTearDown(() async {
        relay.releaseAll();
        relay.releaseBlockedGatewayList();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final channels = await db.select(db.hermesChannelBindings).get();
      final byChannelId = {
        for (final channel in channels) channel.channelId: channel,
      };
      final successful = await repository.queueText(
        conversationId: byChannelId['channel-success']!.conversationId,
        text: 'topology auth must fence this success',
      );
      await repository.queueText(
        conversationId: byChannelId['channel-terminal']!.conversationId,
        text: 'terminal response',
      );
      await Future.wait([
        relay.successStarted.future,
        relay.terminalStarted.future,
      ]);
      relay.blockNextGatewayList();
      final synchronization = session.synchronizeNow();
      final synchronizationExpectation = expectLater(
        synchronization,
        throwsStateError,
      );
      await relay.gatewayListBlockEntered!.future;

      relay.releaseTerminal();
      await _eventually(() => accountDepartures == 1);
      relay.listGatewayErrorAfterBlock = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 401,
      );
      relay.releaseBlockedGatewayList();
      try {
        await _eventually(() => authorizationDepartures == 1);
      } finally {
        relay.releaseSuccess();
      }
      await synchronizationExpectation;
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);

      expect(authorizationDepartures, 1);
      expect(
        (await db.select(db.messages).get())
            .singleWhere((message) => message.id == successful.localMessageId)
            .status,
        MessageStatus.sending,
      );
    },
  );

  for (final initial in [true, false]) {
    test(
      '${initial ? 'initial' : 'periodic'} register account deletion stops every gateway',
      () async {
        final relay = _FakeRelay();
        if (!initial) {
          relay.gateways
            ..clear()
            ..add(
              const HermesRelayGateway(gatewayId: 'gateway-0', active: true),
            );
          relay.channelsByGateway['gateway-0'] = const [
            HermesRelayChannel(
              gatewayId: 'gateway-0',
              channelId: 'channel-0',
              displayName: 'Existing helper',
              archived: false,
            ),
          ];
          relay.deviceCreatedAtByGateway['gateway-0'] = 1;
        }
        void addDiscoveredGateways() {
          relay.gateways.addAll(const [
            HermesRelayGateway(gatewayId: 'gateway-retiring', active: true),
            HermesRelayGateway(gatewayId: 'gateway-healthy', active: true),
          ]);
          relay.channelsByGateway['gateway-retiring'] = const [
            HermesRelayChannel(
              gatewayId: 'gateway-retiring',
              channelId: 'channel-retiring',
              displayName: 'Retiring helper',
              archived: false,
            ),
          ];
          relay.channelsByGateway['gateway-healthy'] = const [
            HermesRelayChannel(
              gatewayId: 'gateway-healthy',
              channelId: 'channel-healthy',
              displayName: 'Healthy helper',
              archived: false,
            ),
          ];
          relay.deviceCreatedAtByGateway['gateway-retiring'] = 1;
          relay.deviceCreatedAtByGateway['gateway-healthy'] = 1;
          relay.registerErrorGatewayId = 'gateway-retiring';
          relay.registerError = const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 409,
            code: HermesRelayErrorCode.accountDeleting,
          );
        }

        if (initial) addDiscoveredGateways();
        final session = HermesRelaySession(
          repository: repository,
          relay: relay,
          identityGuard: guard,
          topologyRefreshInterval: const Duration(minutes: 5),
        );

        await session.start(
          localDeviceId: '11111111-1111-4111-8111-111111111111',
        );
        if (!initial) {
          addDiscoveredGateways();
          await session.synchronizeNow();
        }
        await session.waitForIdle();

        expect(relay.openedGatewayIds, isNot(contains('gateway-healthy')));
        expect(relay.pagedGatewayIds, isNot(contains('gateway-healthy')));
        final gateways = await db.select(db.hermesGatewayAccounts).get();
        expect(gateways, isNotEmpty);
        expect(
          gateways.map((gateway) => gateway.availability),
          everyElement(HermesGatewayAvailability.unavailable),
        );
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      },
    );
  }

  test(
    'partial topology refresh updates healthy routes and retains unreadable history',
    () async {
      final logs = captureServiceFailureLogs();
      final relay = _FakeRelay();
      relay.gateways.add(
        const HermesRelayGateway(gatewayId: 'gateway-2', active: true),
      );
      relay.channelsByGateway['gateway-2'] = const [
        HermesRelayChannel(
          gatewayId: 'gateway-2',
          channelId: 'channel-2',
          displayName: 'Other helper',
          archived: false,
        ),
      ];
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final before = await db.select(db.hermesChannelBindings).get();
      relay.channelsByGateway['gateway-1'] = [];
      relay.channelsByGateway['gateway-2'] = [];
      relay.channelListFailureGatewayId = 'gateway-2';

      await session.synchronizeNow();

      final gateways = await db.select(db.hermesGatewayAccounts).get();
      expect(
        gateways.singleWhere((g) => g.gatewayId == 'gateway-1').availability,
        HermesGatewayAvailability.available,
      );
      expect(
        gateways.singleWhere((g) => g.gatewayId == 'gateway-2').availability,
        HermesGatewayAvailability.available,
      );
      final channels = await db.select(db.hermesChannelBindings).get();
      expect(
        channels.map((channel) => channel.conversationId),
        unorderedEquals(before.map((channel) => channel.conversationId)),
      );
      expect(
        channels.singleWhere((c) => c.channelId == 'channel-1').availability,
        HermesChannelAvailability.missing,
      );
      expect(
        channels.singleWhere((c) => c.channelId == 'channel-2').availability,
        HermesChannelAvailability.available,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.hermes_session.timed_out'),
            contains('operation=gateway_channels'),
            contains('reason=gateway_read_unknown'),
            contains('errorCode=provider_timeout'),
            contains('errorRuntimeType='),
          ),
        ),
      );
    },
  );

  test(
    'a listed gateway whose channel read fails keeps its live socket',
    () async {
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      await session.waitForIdle();
      final socket = relay.sockets.single;
      expect(socket.isClosed, isFalse);
      final logs = captureServiceFailureLogs();
      relay.channelListFailureGatewayId = 'gateway-1';

      await session.synchronizeNow();

      expect(relay.sockets.single, same(socket));
      expect(socket.isClosed, isFalse);
      expect(
        logs.where((line) => line.contains('operation=socket_retire')),
        isEmpty,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.hermes_session.timed_out'),
            contains('operation=gateway_channels'),
            contains('reason=gateway_read_unknown'),
          ),
        ),
      );
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.available,
      );
      expect(
        (await db.select(db.hermesChannelBindings).getSingle()).availability,
        HermesChannelAvailability.available,
      );
    },
  );

  test(
    'a listed gateway whose channel read fails twice in a row keeps its live '
    'socket',
    () async {
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      await session.waitForIdle();
      final socket = relay.sockets.single;
      expect(socket.isClosed, isFalse);
      final readsBefore = relay.operations
          .where((operation) => operation == 'list-channels')
          .length;
      final logs = captureServiceFailureLogs();
      relay.channelListFailureGatewayId = 'gateway-1';

      // The second pass carries what the first carried pass applied.
      await session.synchronizeNow();
      await session.synchronizeNow();

      expect(
        relay.operations.where((operation) => operation == 'list-channels'),
        hasLength(readsBefore + 2),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.hermes_session.timed_out'),
            contains('operation=gateway_channels'),
            contains('reason=gateway_read_unknown'),
          ),
        ),
      );
      expect(relay.sockets.single, same(socket));
      expect(socket.isClosed, isFalse);
      expect(
        logs.where(
          (line) =>
              line.contains('operation=socket_replace') ||
              line.contains('operation=socket_retire'),
        ),
        isEmpty,
      );
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.available,
      );
      expect(
        (await db.select(db.hermesChannelBindings).getSingle()).availability,
        HermesChannelAvailability.available,
      );
    },
  );

  group('a first pass with no applied topology', () {
    // What an earlier process left behind: a known gateway and channel with
    // one message accepted for sending.
    Future<void> seedAcceptedMessage() async {
      await repository.applyTopologySnapshot(
        const HermesTopologySnapshot(
          localDeviceId: _localDeviceId,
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
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      await repository.queueText(
        conversationId: channel.conversationId,
        text: 'accepted before the restart',
      );
    }

    test('keeps an accepted message queued when the channel read times out '
        'and sends it after the next good read', () async {
      await seedAcceptedMessage();
      final relay = _FakeRelay()..channelListFailureGatewayId = 'gateway-1';
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _localDeviceId);
      await session.waitForIdle();

      final waiting = await db.select(db.hermesOutboxItems).getSingle();
      expect(waiting.state, HermesOutboxState.queued);
      // The agent still shows "Offline" until its channels can be read.
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.unavailable,
      );
      expect(relay.submittedIds, isEmpty);

      relay.channelListFailureGatewayId = null;
      await session.synchronizeNow();
      await _eventually(() => relay.submittedIds.isNotEmpty);
      await session.waitForIdle();

      expect(relay.submittedIds, hasLength(1));
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.available,
      );
      expect(
        (await db.select(db.hermesOutboxItems).get()).map((item) => item.state),
        isNot(contains(HermesOutboxState.failed)),
      );
    });

    test('still fails an accepted message when the relay no longer lists '
        'the gateway', () async {
      await seedAcceptedMessage();
      final relay = _FakeRelay()..gateways.clear();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _localDeviceId);
      await session.waitForIdle();

      final failed = await db.select(db.hermesOutboxItems).getSingle();
      expect(failed.state, HermesOutboxState.failed);
      expect(failed.reasonCode, HermesOutboxReasonCode.gatewayUnavailable);
      expect(
        (await db.select(db.hermesGatewayAccounts).getSingle()).availability,
        HermesGatewayAvailability.unavailable,
      );
      expect(relay.submittedIds, isEmpty);
    });
  });

  test(
    'a legacy whole-pass stop also pauses a listed gateway whose channel read '
    'failed',
    () async {
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      await session.waitForIdle();
      final socket = relay.sockets.single;
      expect(socket.isClosed, isFalse);
      // A readable gateway saved for another recipient with recovery debt
      // stops the whole legacy pass.
      relay.gateways.add(
        const HermesRelayGateway(gatewayId: 'gateway-2', active: true),
      );
      relay.channelsByGateway['gateway-2'] = const [
        HermesRelayChannel(
          gatewayId: 'gateway-2',
          channelId: 'channel-2',
          displayName: 'Other helper',
          archived: false,
        ),
      ];
      await db
          .into(db.hermesGatewayAccounts)
          .insert(
            HermesGatewayAccountsCompanion.insert(
              gatewayId: 'gateway-2',
              localDeviceId: '22222222-2222-4222-8222-222222222222',
              recoveryState: const Value(HermesRecoveryState.missingAckProof),
            ),
          );
      final logs = captureServiceFailureLogs();
      relay.channelListFailureGatewayId = 'gateway-1';

      await session.synchronizeNow();

      expect(relay.openedGatewayIds, isNot(contains('gateway-2')));
      expect(socket.isClosed, isTrue);
      expect(
        logs,
        contains(
          allOf(
            contains('operation=socket_replace'),
            contains('detachReason=topology_refresh'),
          ),
        ),
      );
    },
  );

  test('a background drain keeps the legacy whole-pass stop', () async {
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: _localDeviceId);
    await session.waitForIdle();
    final socket = relay.sockets.single;
    // The healthy gateway is now saved for another recipient with recovery
    // debt, which stops the whole legacy pass.
    await db
        .update(db.hermesGatewayAccounts)
        .write(
          const HermesGatewayAccountsCompanion(
            localDeviceId: Value('22222222-2222-4222-8222-222222222222'),
            recoveryState: Value(HermesRecoveryState.missingAckProof),
          ),
        );

    await session.synchronizeNow(backgroundDrain: true);

    expect(socket.isClosed, isTrue);
    expect(relay.openedGatewayIds, ['gateway-1']);
  });

  for (final (:name, :listed) in [
    (name: 'removed', listed: <HermesRelayGateway>[]),
    (
      name: 'unavailable',
      listed: [const HermesRelayGateway(gatewayId: 'gateway-1', active: false)],
    ),
  ]) {
    test('a background drain retires a healthy gateway the relay reports as '
        '$name', () async {
      final relay = _VersionedFakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      await session.waitForIdle();
      final socket = relay.sockets.single;
      final registrations = relay.v2RegistrationCalls;
      final active = [...relay.gateways];

      relay.gateways
        ..clear()
        ..addAll(listed);
      await session.synchronizeNow(backgroundDrain: true);

      expect(socket.isClosed, isTrue);
      expect(relay.v2RegistrationCalls, registrations);

      relay.gateways
        ..clear()
        ..addAll(active);
      await session.synchronizeNow(backgroundDrain: true);

      expect(relay.v2RegistrationCalls, registrations + 1);
      expect(relay.sockets.last.isClosed, isFalse);
    });
  }

  test(
    'push failures do not block message work and retry independently',
    () async {
      final pushLogs = _captureBreadcrumbs();
      await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: 'channel-1',
        displayName: 'Helper',
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 1,
        events: [
          _event(
            1,
            'awaiting ACK repair',
            'hermes_to_app',
            1001,
          ).toRemoteEvent(),
        ],
      );
      final channel = (await db.select(db.hermesChannelBindings).get()).single;
      await repository.queueText(
        conversationId: channel.conversationId,
        text: 'outbox survives push failure',
      );
      final relay = _FakeRelay()
        ..putPushFailuresRemaining = 1
        ..pages.add(
          _page([
            _event(2, 'catch-up survives push failure', 'hermes_to_app', 2002),
          ]),
        );
      final push = _PushSource(
        const HermesPushToken(HermesPushProvider.fcm, 'retry-private-token'),
      );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration(hours: 1)],
        pushRetryDelays: const [Duration(milliseconds: 50)],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        pushTokenSource: push,
      );
      await session.waitForIdle();

      var snapshot = await repository.loadGatewayDeliverySnapshot('gateway-1');
      expect((snapshot!.receiveCursor, snapshot.acknowledgedCursor), (2, 2));
      expect(snapshot.pendingItems, isEmpty);
      expect(
        (await db.select(db.messages).get()).map((message) => message.content),
        contains('catch-up survives push failure'),
      );
      expect(relay.putTokens, hasLength(1));

      await _eventually(() => relay.putTokens.length == 2);

      relay.deletePushFailuresRemaining = 1;
      push.changes.add(null);
      await _eventually(() => relay.deletePushCalls == 1);
      relay.pages.add(
        _page([
          _event(12, 'catch-up survives revoke failure', 'hermes_to_app', 3003),
        ]),
      );
      await session.synchronizeNow();
      snapshot = await repository.loadGatewayDeliverySnapshot('gateway-1');
      expect((snapshot!.receiveCursor, snapshot.acknowledgedCursor), (12, 12));

      await _eventually(() => relay.deletePushCalls == 2);
      expect(
        pushLogs.where((e) => e.event == LogEvents.apiHermesPushTimedOut.id),
        hasLength(2),
      );
      expect(
        pushLogs.where((e) => e.event == LogEvents.apiHermesPushOk.id),
        isNotEmpty,
      );
      expect(pushLogs.toString(), isNot(contains('retry-private-token')));
    },
  );

  test('ordinary reconnect renewal does not re-register push', () async {
    final relay = _FakeRelay();
    final push = _PushSource(
      const HermesPushToken(HermesPushProvider.fcm, 'lifecycle-private-token'),
    );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      reconnectDelays: const [Duration.zero],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      pushTokenSource: push,
    );
    await session.waitForIdle();

    await relay.sockets.single.controller.close();
    await _eventually(() => relay.sockets.length == 2);
    await session.waitForIdle();

    expect(relay.putTokens, hasLength(1));
  });

  test(
    'unchanged push token is not re-sent across resume and reconnect',
    () async {
      final relay = _VersionedFakeRelay();
      final push = _PushSource(
        const HermesPushToken(HermesPushProvider.fcm, 'same-token'),
      );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      addTearDown(push.changes.close);
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        pushTokenSource: push,
      );
      await session.waitForIdle();
      expect(relay.v2RegistrationCalls, 1);
      expect(relay.putTokens, hasLength(1));

      push.changes.add(
        const HermesPushToken(HermesPushProvider.fcm, 'same-token'),
      );
      await session.waitForIdle();
      expect(relay.putTokens, hasLength(1));

      await session.synchronizeNow();
      expect(relay.v2RegistrationCalls, 2);
      relay.blockNextOpen();
      await relay.sockets.last.controller.close();
      await relay.openBlockEntered!.future;
      relay.releaseBlockedOpen();
      await session.waitForIdle();
      expect(relay.v2RegistrationCalls, 3);
      expect(relay.putTokens, hasLength(1));

      push.changes.add(
        const HermesPushToken(HermesPushProvider.fcm, 'new-token'),
      );
      await session.waitForIdle();
      expect(relay.putTokens.map((token) => token.value), [
        'same-token',
        'new-token',
      ]);
    },
  );

  test('topology reconciliation renews an existing device lease', () async {
    final relay = _FakeRelay();
    final push = _PushSource(
      const HermesPushToken(HermesPushProvider.fcm, 'lease-private-token'),
    );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      reconnectDelays: const [Duration.zero],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      pushTokenSource: push,
    );
    await session.waitForIdle();

    await session.synchronizeNow();

    expect(
      relay.operations.where((operation) => operation == 'register-device'),
      hasLength(2),
    );
    expect(relay.sockets, hasLength(2));
    expect(relay.sockets.first.isClosed, isTrue);
    expect(relay.putTokens, hasLength(1));
  });

  test(
    'topology lifecycle change restores unchanged push and live socket',
    () async {
      final relay = _FakeRelay();
      final push = _PushSource(
        const HermesPushToken(HermesPushProvider.fcm, 'lease-private-token'),
      );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        pushTokenSource: push,
      );
      await session.waitForIdle();
      final firstSocket = relay.sockets.single;

      relay.deviceCreatedAtByGateway['gateway-1'] = 2;
      await session.synchronizeNow();
      await _eventually(() => relay.sockets.length == 2);
      await _eventually(() => relay.putTokens.length == 2);

      expect(firstSocket.isClosed, isTrue);
      expect(relay.putTokens.map((token) => token.value), [
        'lease-private-token',
        'lease-private-token',
      ]);
      expect(relay.serverPushTokens['gateway-1']?.value, 'lease-private-token');
    },
  );

  test('new device lifecycle re-registers unchanged desired push', () async {
    final relay = _FakeRelay();
    final push = _PushSource(
      const HermesPushToken(HermesPushProvider.fcm, 'lifecycle-private-token'),
    );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      reconnectDelays: const [Duration.zero],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      pushTokenSource: push,
    );
    await session.waitForIdle();

    relay.deviceCreatedAtByGateway['gateway-1'] = 2;
    await relay.sockets.single.controller.close();
    await _eventually(() => relay.sockets.length == 2);
    await _eventually(() => relay.putTokens.length == 2);

    expect(relay.putTokens.map((token) => token.value), [
      'lifecycle-private-token',
      'lifecycle-private-token',
    ]);
  });

  test(
    'stale push completion cannot mark a new device lifecycle applied',
    () async {
      final relay = _FakeRelay()..blockNextPut();
      final push = _PushSource(
        const HermesPushToken(
          HermesPushProvider.fcm,
          'lifecycle-barrier-private-token',
        ),
      );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      final started = session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        pushTokenSource: push,
      );
      await relay.putBlockEntered!.future;
      expect(
        relay.serverPushTokens['gateway-1']?.value,
        'lifecycle-barrier-private-token',
      );

      relay.deviceCreatedAtByGateway['gateway-1'] = 2;
      await relay.sockets.single.controller.close();
      await _eventually(
        () => relay.registeredCreatedAtByGateway['gateway-1'] == 2,
      );
      expect(relay.serverPushTokens['gateway-1'], equals(null));

      relay.releaseBlockedPut();
      await started;
      await _eventually(() => relay.putTokens.length == 2);

      expect(relay.putTokens.map((token) => token.value), [
        'lifecycle-barrier-private-token',
        'lifecycle-barrier-private-token',
      ]);
      expect(
        relay.serverPushTokens['gateway-1']?.value,
        'lifecycle-barrier-private-token',
      );
    },
  );

  test('explicit synchronization discovers and binds a new channel', () async {
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');

    relay.channelsByGateway['gateway-1']!.add(
      const HermesRelayChannel(
        gatewayId: 'gateway-1',
        channelId: 'channel-2',
        displayName: 'Second helper',
        archived: false,
      ),
    );
    await session.synchronizeNow();

    expect(await db.select(db.hermesChannelBindings).get(), hasLength(2));
  });

  test('periodic reconciliation starts a newly discovered gateway', () async {
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      topologyRefreshInterval: const Duration(milliseconds: 1),
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');

    relay.gateways.add(
      const HermesRelayGateway(gatewayId: 'gateway-2', active: true),
    );
    relay.channelsByGateway['gateway-2'] = [
      const HermesRelayChannel(
        gatewayId: 'gateway-2',
        channelId: 'channel-2',
        displayName: 'Other gateway helper',
        archived: false,
      ),
    ];
    await _eventually(() => relay.openedGatewayIds.contains('gateway-2'));

    expect(await db.select(db.hermesGatewayAccounts).get(), hasLength(2));
    expect(relay.openedGatewayIds, contains('gateway-2'));
    expect(relay.pagedGatewayIds, contains('gateway-2'));
  });

  test('explicit reconciliation retires a relay-removed gateway', () async {
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final socket = relay.sockets.single;

    relay.gateways.clear();
    await session.synchronizeNow();

    expect(socket.isClosed, isTrue);
    expect(relay.openedGatewayIds, ['gateway-1']);
  });

  test(
    'retirement during a blocked page neither applies nor acknowledges it',
    () async {
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );

      relay.pages.add(
        _page([_event(1, 'retired in flight', 'hermes_to_app', 1001)]),
      );
      relay.blockNextPage();
      relay.sockets.single.controller.add({'type': 'event'});
      await relay.pageBlockEntered!.future;

      relay.gateways.clear();
      Object? topologyError;
      final topology = session.synchronizeNow().catchError((Object error) {
        topologyError = error;
      });
      var disposalCompleted = false;
      final disposal = session
          .dispose(cause: HermesSocketRetireCause.lifecycle)
          .whenComplete(() {
            disposalCompleted = true;
          });
      await Future<void>.delayed(Duration.zero);

      expect(disposalCompleted, isFalse);
      expect(await db.select(db.messages).get(), isEmpty);
      expect(relay.operations, isNot(contains('ack-1')));

      relay.releaseBlockedPage();
      await Future.wait([topology, disposal]);

      expect(topologyError, isA<StateError>());
      expect(await db.select(db.messages).get(), isEmpty);
      expect(relay.operations, isNot(contains('ack-1')));
    },
  );

  test('topology removal waits for an applied page and its ACK', () async {
    final blockingRepository = _BlockingRepository(repository)
      ..blockNextApplyAfterCommit();
    final relay = _FakeRelay()
      ..pages.add(
        _page([_event(1, 'applied before retire', 'hermes_to_app', 1001)]),
      );
    final session = HermesRelaySession(
      repository: blockingRepository,
      relay: relay,
      identityGuard: guard,
    );
    final started = session.start(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
    );
    await blockingRepository.applyCommitted!.future;

    relay.gateways.clear();
    final removal = session.synchronizeNow();
    await Future<void>.delayed(Duration.zero);
    blockingRepository.releaseBlockedApply();
    await Future.wait([started, removal]);
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);

    final snapshot = await repository.loadGatewayDeliverySnapshot('gateway-1');
    expect((snapshot!.receiveCursor, snapshot.acknowledgedCursor), (1, 1));
    expect(relay.operations, contains('ack-1'));
  });

  test(
    'dispose drains blocked topology commit and installs no later listeners',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..blockNextTopologyAfterCommit();
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
        topologyRefreshInterval: const Duration(milliseconds: 1),
      );
      Object? startupError;
      final started = session
          .start(localDeviceId: '11111111-1111-4111-8111-111111111111')
          .catchError((Object error) {
            startupError = error;
          });
      await blockingRepository.topologyCommitted!.future;

      var disposalCompleted = false;
      final disposal = session
          .dispose(cause: HermesSocketRetireCause.lifecycle)
          .whenComplete(() {
            disposalCompleted = true;
          });
      await Future<void>.delayed(Duration.zero);
      expect(disposalCompleted, isFalse);

      blockingRepository.releaseBlockedTopology();
      await Future.wait([started, disposal]);
      final operationCount = relay.operations.length;
      await Future<void>.delayed(const Duration(milliseconds: 5));

      expect(startupError, equals(null));
      expect(blockingRepository.pendingGatewayWatchCount, 0);
      expect(relay.operations, contains('register-device'));
      expect(relay.operations, isNot(contains('open-live')));
      expect(relay.operations, hasLength(operationCount));
    },
  );

  test('fast remove and re-add waits for retired gateway work', () async {
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');

    relay.blockNextPage();
    relay.sockets.single.controller.add({'type': 'event'});
    await relay.pageBlockEntered!.future;
    relay.gateways.clear();
    var removalCompleted = false;
    final removal = session.synchronizeNow().whenComplete(() {
      removalCompleted = true;
    });
    await Future<void>.delayed(Duration.zero);
    expect(removalCompleted, isFalse);

    relay.releaseBlockedPage();
    await removal;

    relay.gateways.add(
      const HermesRelayGateway(gatewayId: 'gateway-1', active: true),
    );
    await session.synchronizeNow();
    await _eventually(() => relay.sockets.length >= 2);
    expect(relay.sockets.first.isClosed, isTrue);
  });

  test('concurrent dispose callers share the same cleanup', () async {
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');

    final first = session.dispose(cause: HermesSocketRetireCause.lifecycle);
    final second = session.dispose(cause: HermesSocketRetireCause.lifecycle);

    expect(identical(first, second), isTrue);
    await Future.wait([first, second]);
    expect(relay.sockets.single.isClosed, isTrue);
  });

  test('dispose waits for active message work to cross its fence', () async {
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    relay.blockNextPage();
    relay.sockets.single.controller.add({'type': 'event'});
    await relay.pageBlockEntered!.future;

    var disposalCompleted = false;
    final disposal = session
        .dispose(cause: HermesSocketRetireCause.lifecycle)
        .whenComplete(() {
          disposalCompleted = true;
        });
    await Future<void>.delayed(Duration.zero);
    expect(disposalCompleted, isFalse);

    relay.releaseBlockedPage();
    await disposal;
    expect(disposalCompleted, isTrue);
    expect(relay.sockets.single.isClosed, isTrue);
  });

  test('channel-not-found work reconciles topology before retry', () async {
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      reconnectDelays: const [Duration(hours: 1)],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');

    final missingChannelEvent = _event(
      1,
      'arrived before topology',
      'hermes_to_app',
      1001,
      channelId: 'channel-2',
    );
    relay.pages.addAll([
      _page([missingChannelEvent]),
      _page([missingChannelEvent]),
    ]);
    relay.afterPage = () {
      relay.afterPage = null;
      relay.channelsByGateway['gateway-1']!.add(
        const HermesRelayChannel(
          gatewayId: 'gateway-1',
          channelId: 'channel-2',
          displayName: 'Late helper',
          archived: false,
        ),
      );
    };

    await session.synchronizeNow();
    await _eventually(
      () => relay.operations
          .where((operation) => operation == 'ack-1')
          .isNotEmpty,
    );

    expect(
      (await db.select(db.messages).get()).map((message) => message.content),
      contains('arrived before topology'),
    );
  });

  test('initial catch-up repairs a channel created during startup', () async {
    final relay = _FakeRelay();
    final missingChannelEvent = _event(
      1,
      'startup topology race',
      'hermes_to_app',
      1001,
      channelId: 'channel-2',
    );
    relay.pages.addAll([
      _page([missingChannelEvent]),
      _page([missingChannelEvent]),
    ]);
    relay.afterPage = () {
      relay.afterPage = null;
      relay.channelsByGateway['gateway-1']!.add(
        const HermesRelayChannel(
          gatewayId: 'gateway-1',
          channelId: 'channel-2',
          displayName: 'Startup helper',
          archived: false,
        ),
      );
    };
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');

    expect(
      (await db.select(db.messages).get()).map((message) => message.content),
      contains('startup topology race'),
    );
  });

  test('initial catch-up repairs two sequential new-channel races', () async {
    final relay = _FakeRelay();
    final secondChannelEvent = _event(
      1,
      'first startup topology race',
      'hermes_to_app',
      1001,
      channelId: 'channel-2',
    );
    final thirdChannelEvent = _event(
      2,
      'second startup topology race',
      'hermes_to_app',
      2002,
      channelId: 'channel-3',
    );
    relay.pages.addAll([
      _page([secondChannelEvent]),
      _page([secondChannelEvent]),
      _page([thirdChannelEvent]),
      _page([thirdChannelEvent]),
    ]);
    relay.afterPage = () {
      if (relay.pageCalls == 1) {
        relay.channelsByGateway['gateway-1']!.add(
          const HermesRelayChannel(
            gatewayId: 'gateway-1',
            channelId: 'channel-2',
            displayName: 'Second startup helper',
            archived: false,
          ),
        );
      } else if (relay.pageCalls == 3) {
        relay.channelsByGateway['gateway-1']!.add(
          const HermesRelayChannel(
            gatewayId: 'gateway-1',
            channelId: 'channel-3',
            displayName: 'Third startup helper',
            archived: false,
          ),
        );
      }
    };
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');

    expect(
      (await db.select(db.messages).get()).map((message) => message.content),
      containsAll([
        'first startup topology race',
        'second startup topology race',
      ]),
    );
  });

  test(
    'initial catch-up stops repairing when the cursor makes no progress',
    () async {
      final relay = _FakeRelay();
      final missingChannelEvent = _event(
        1,
        'never appears in topology',
        'hermes_to_app',
        1001,
        channelId: 'channel-missing',
      );
      relay.pages.addAll([
        _page([missingChannelEvent]),
        _page([missingChannelEvent]),
      ]);
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );

      expect(relay.pageCalls, 2);
      expect(relay.sockets, isEmpty);
      expect(await db.select(db.messages).get(), isEmpty);
    },
  );

  test('socket cleanup errors are contained while reconnecting', () async {
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      reconnectDelays: const [Duration.zero],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');

    relay.sockets.first.closeError = StateError('cleanup failed');
    relay.sockets.first.controller.addError(StateError('socket failed'));
    await _eventually(() => relay.sockets.length == 2);

    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
  });

  test('live socket account deletion stops every gateway', () async {
    final relay = _FakeRelay();
    relay.gateways.add(
      const HermesRelayGateway(gatewayId: 'gateway-2', active: true),
    );
    relay.channelsByGateway['gateway-2'] = [
      const HermesRelayChannel(
        gatewayId: 'gateway-2',
        channelId: 'channel-2',
        displayName: 'Second helper',
        archived: false,
      ),
    ];
    var accountDepartures = 0;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      reconnectDelays: const [Duration.zero],
      onAccountDeleting: () => accountDepartures++,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    expect(relay.sockets, hasLength(2));

    relay.sockets.first.controller.addError(
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.accountDeleting,
      ),
    );
    final firstConversation =
        (await db.select(db.hermesChannelBindings).get()).first.conversationId;
    await repository
        .watchConversationDelivery(firstConversation)
        .firstWhere(
          (delivery) =>
              delivery.availability ==
              HermesConversationAvailability.unavailable,
        );
    await session.waitForIdle();

    expect(accountDepartures, 1);
    expect(
      (await db.select(db.hermesGatewayAccounts).get()).map(
        (gateway) => gateway.availability,
      ),
      everyElement(HermesGatewayAvailability.unavailable),
    );
    expect(relay.sockets, everyElement(isA<_SessionSocket>()));
    expect(relay.sockets.every((socket) => socket.isClosed), isTrue);
    expect(relay.openedGatewayIds, ['gateway-1', 'gateway-2']);
  });

  test(
    'push refresh and revoke cannot be lost during the initial read',
    () async {
      final relay = _FakeRelay();
      final push = RacingPushSource();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      final started = session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        pushTokenSource: push,
      );
      await push.readEntered.future;
      expect(push.changes.hasListener, isTrue);
      push.changes.add(
        const HermesPushToken(
          HermesPushProvider.fcm,
          'startup-refreshed-private-token',
        ),
      );
      push.changes.add(null);
      await Future<void>.delayed(Duration.zero);
      push.completeInitial(
        const HermesPushToken(
          HermesPushProvider.fcm,
          'startup-stale-private-token',
        ),
      );
      await started;

      expect(relay.putTokens, isEmpty);
      expect(relay.deletePushCalls, 1);
    },
  );

  test(
    'failed initial push read cannot block message synchronization',
    () async {
      final relay = _FakeRelay();
      final push = FailingPushSource();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        pushRetryDelays: const [Duration(hours: 1)],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        pushTokenSource: push,
      );

      expect(relay.openedGatewayIds, ['gateway-1']);
      expect(relay.pageCalls, greaterThan(0));
    },
  );

  test(
    'hanging initial push read cannot block message synchronization',
    () async {
      final relay = _FakeRelay();
      final push = HangingPushSource();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        pushTokenSource: push,
      );

      expect(relay.openedGatewayIds, ['gateway-1']);
      expect(relay.pageCalls, greaterThan(0));
    },
  );

  test('a timed-out push read can be superseded by a later retry', () async {
    final relay = _FakeRelay();
    final push = _FirstReadHangsPushSource(
      const HermesPushToken(
        HermesPushProvider.fcm,
        'retry-after-hung-read-private-token',
      ),
    );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      pushRetryDelays: const [Duration.zero],
      pushSourceReadTimeout: const Duration(milliseconds: 5),
    );
    await session.start(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      pushTokenSource: push,
    );

    await _eventually(() => push.readCalls >= 2 && relay.putTokens.isNotEmpty);
    expect(relay.putTokens.single.value, 'retry-after-hung-read-private-token');
    await session
        .dispose(cause: HermesSocketRetireCause.lifecycle)
        .timeout(const Duration(milliseconds: 100));
  });

  test('push source stream errors are contained', () async {
    final failureLogs = captureServiceFailureLogs();

    final relay = _FakeRelay();
    final push = _PushSource(null);
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      pushRetryDelays: const [Duration(hours: 1)],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(
      localDeviceId: '11111111-1111-4111-8111-111111111111',
      pushTokenSource: push,
    );

    push.changes.addError(StateError('push source unavailable'));
    await session.synchronizeNow();

    expect(relay.openedGatewayIds, ['gateway-1', 'gateway-1']);
    expect(relay.sockets.first.isClosed, isTrue);
    expect(relay.pageCalls, greaterThan(1));

    await Future<void>.delayed(Duration.zero);
    expectServiceFailureLog(
      failureLogs,
      event: 'sync.hermes_session.degraded',
      source: 'hermes_relay_session',
    );
  });

  test(
    'restart retries receive cursor ACK before reading another page',
    () async {
      await repository.bindChannel(
        gatewayId: 'gateway-1',
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: 'channel-1',
        displayName: 'Helper',
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 3,
        events: [
          _event(
            3,
            'already applied',
            'hermes_to_app',
            1788244496000,
          ).toRemoteEvent(),
        ],
      );
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );

      expect(
        relay.operations.indexOf('ack-3'),
        lessThan(relay.operations.indexOf('page-3')),
      );
      final snapshot = await repository.loadGatewayDeliverySnapshot(
        'gateway-1',
      );
      expect(snapshot!.acknowledgedCursor, 3);
    },
  );

  test(
    'failed remote ACK leaves the durable local ACK cursor behind',
    () async {
      final firstRelay = _FakeRelay()
        ..pages.add(
          _page([
            _event(1, 'applied before failed ACK', 'hermes_to_app', 1001),
          ]),
        )
        ..ackFailuresRemaining = 1;
      final firstSession = HermesRelaySession(
        repository: repository,
        relay: firstRelay,
        identityGuard: guard,
      );
      addTearDown(
        () => firstSession.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await expectLater(
        firstSession.start(
          localDeviceId: '11111111-1111-4111-8111-111111111111',
        ),
        throwsA(isA<HermesRelayTransportException>()),
      );
      var snapshot = await repository.loadGatewayDeliverySnapshot('gateway-1');
      expect((snapshot!.receiveCursor, snapshot.acknowledgedCursor), (1, 0));
      expect(
        (await db.select(db.messages).get()).single.content,
        'applied before failed ACK',
      );

      final secondRelay = _FakeRelay();
      final secondSession = HermesRelaySession(
        repository: repository,
        relay: secondRelay,
        identityGuard: guard,
      );
      addTearDown(
        () => secondSession.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await secondSession.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      expect(
        secondRelay.operations.indexOf('ack-1'),
        lessThan(secondRelay.operations.indexOf('page-1')),
      );
      snapshot = await repository.loadGatewayDeliverySnapshot('gateway-1');
      expect((snapshot!.receiveCursor, snapshot.acknowledgedCursor), (1, 1));
    },
  );

  test(
    'coalesces live wakes and reconnects with authoritative catch-up',
    () async {
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final initialPageCalls = relay.pageCalls;

      relay.blockNextPage();
      relay.sockets.single.controller.add({'type': 'event'});
      await relay.pageBlockEntered!.future;
      for (var wake = 0; wake < 3; wake++) {
        relay.sockets.single.controller.add({'type': 'event'});
      }
      relay.releaseBlockedPage();
      await session.waitForIdle();
      expect(relay.pageCalls - initialPageCalls, 2);

      final beforeReconnectPageCalls = relay.pageCalls;
      await relay.sockets.first.controller.close();
      await _eventually(
        () =>
            relay.sockets.length == 2 &&
            relay.pageCalls > beforeReconnectPageCalls,
      );
      await session.waitForIdle();
      expect(
        relay.operations.where((operation) => operation == 'open-live'),
        hasLength(2),
      );
      final reconnectRegister = relay.operations.indexOf('register-device', 4);
      final reconnectPage = relay.operations.indexOf(
        'page-0',
        reconnectRegister + 1,
      );
      final reconnectOpen = relay.operations.indexOf(
        'open-live',
        reconnectPage + 1,
      );
      expect(reconnectRegister, isNonNegative);
      expect(reconnectRegister, lessThan(reconnectPage));
      expect(reconnectPage, lessThan(reconnectOpen));
    },
  );

  test(
    'does not replace a lost socket until reconnect catch-up completes',
    () async {
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );

      relay.blockNextPage();
      await relay.sockets.first.controller.close();
      await relay.pageBlockEntered!.future;
      expect(relay.sockets, hasLength(1));
      relay.releaseBlockedPage();

      await _eventually(() => relay.sockets.length == 2);
      expect(
        relay.operations.where((operation) => operation == 'register-device'),
        hasLength(2),
      );
      expect(
        relay.operations.where((operation) => operation == 'open-live'),
        hasLength(2),
      );
    },
  );

  test(
    'identity change after a network await blocks stale local writes',
    () async {
      final relay = _FakeRelay()
        ..pages.add(_page([_event(1, 'must stay remote', 'hermes_to_app', 1)]))
        ..afterPage = () => currentUser = 'account-two';
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await expectLater(
        session.start(localDeviceId: '11111111-1111-4111-8111-111111111111'),
        throwsA(isA<SyncOwnershipException>()),
      );
      expect(await db.select(db.messages).get(), isEmpty);
      expect(relay.sockets, isEmpty);
    },
  );

  test('identity change during live work closes the active socket', () async {
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');

    currentUser = 'account-two';
    relay.sockets.single.controller.add({'type': 'event'});
    await _eventually(() => relay.sockets.single.isClosed);
    await expectLater(session.synchronizeNow(), throwsStateError);
  });

  test(
    'identity change during reconnect closes prior and new sockets',
    () async {
      final relay = _FakeRelay();
      relay.afterOpen = () {
        if (relay.sockets.length == 2) currentUser = 'account-two';
      };
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );

      await relay.sockets.single.controller.close();
      await _eventually(
        () =>
            relay.sockets.length == 2 &&
            relay.sockets.every((socket) => socket.isClosed),
      );
      await expectLater(session.synchronizeNow(), throwsStateError);
    },
  );

  test(
    'two capability CAS conflicts stop without changing recipient ACK debt',
    () async {
      await _seedV2Pending(repository, throughCursor: 2);
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityProfiles.addAll([
          _capabilityProfile(
            deviceId: '11111111-1111-4111-8111-111111111111',
            generation: '22222222-2222-4222-8222-222222222222',
            revision: 4,
            capabilities: const [],
          ),
          _capabilityProfile(
            deviceId: '11111111-1111-4111-8111-111111111111',
            generation: '22222222-2222-4222-8222-222222222222',
            revision: 5,
            capabilities: const [],
          ),
        ])
        ..capabilityPutErrors.addAll(const [
          HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 409,
            code: HermesRelayErrorCode.staleCapabilityProfile,
          ),
          HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 409,
            code: HermesRelayErrorCode.staleCapabilityProfile,
          ),
        ]);
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration(hours: 1)],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );

      expect((relay.capabilityGetCalls, relay.capabilityPutCalls), (2, 2));
      expect(relay.richPageCalls, 0);
      expect(relay.sockets, isEmpty);
      final snapshot = (await repository.loadGatewayRecovery('gateway-1'))!;
      expect(snapshot.recipientId, '11111111-1111-4111-8111-111111111111');
      expect(snapshot.deviceGeneration, '22222222-2222-4222-8222-222222222222');
      expect(
        (
          snapshot.receiveCursor,
          snapshot.acknowledgedCursor,
          snapshot.pendingAckCursor,
        ),
        (2, 0, 2),
      );
    },
  );

  test(
    'linked topology is enriched only after registration and exact profile',
    () async {
      final breadcrumbs = _captureBreadcrumbs();
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..qualifiedChannelResults.add(
          _qualifiedTopology(
            channels: const [
              (
                channelId: 'channel-1',
                displayName: 'Linked child',
                archived: true,
                parentChannelId: 'root-1',
              ),
              (
                channelId: 'root-1',
                displayName: 'Root',
                archived: false,
                parentChannelId: null,
              ),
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

      await session.start(localDeviceId: _localDeviceId);

      expect(
        relay.operations.indexOf('list-channels'),
        lessThan(relay.operations.indexOf('register-device-v2')),
      );
      expect(
        relay.operations.indexOf('profile-put-4'),
        lessThan(relay.operations.indexOf('list-qualified-channels')),
      );
      expect(relay.qualifiedDeviceIds, [_localDeviceId]);
      expect(relay.qualifiedDeviceGenerations, [
        '22222222-2222-4222-8222-222222222222',
      ]);
      expect(relay.qualifiedCapabilityRevisions, [5]);
      final child = (await db.select(db.hermesChannelBindings).get())
          .singleWhere((binding) => binding.channelId == 'channel-1');
      expect(child.displayName, 'Linked child');
      expect(child.availability, HermesChannelAvailability.archived);
      expect(
        (child.remoteParentKnown, child.remoteParentChannelId),
        (true, 'root-1'),
      );
      expect(_linkedTopologyFallbacks(breadcrumbs), isEmpty);
    },
  );

  final linkedTopologyFallbacks = <({String name, Object error})>[
    (
      name: 'transport 404',
      error: const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 404,
      ),
    ),
    (
      name: 'generic parser failure',
      error: StateError(_privateTopologySentinel),
    ),
  ];
  for (final fallback in linkedTopologyFallbacks) {
    test(
      '${fallback.name} keeps linked history with one sanitized diagnostic',
      () async {
        final breadcrumbs = _captureBreadcrumbs();
        await repository.applyTopologySnapshot(
          const HermesTopologySnapshot(
            localDeviceId: _localDeviceId,
            gateways: [
              HermesTopologyGateway(
                gatewayId: 'gateway-1',
                channels: [
                  HermesTopologyChannel(
                    channelId: 'root-1',
                    displayName: 'Root',
                    archived: false,
                    parent: HermesTopologyParent.root(),
                  ),
                  HermesTopologyChannel(
                    channelId: 'channel-1',
                    displayName: 'Linked child',
                    archived: false,
                    parent: HermesTopologyParent.child('root-1'),
                  ),
                ],
              ),
            ],
          ),
        );
        final childBefore = (await db.select(db.hermesChannelBindings).get())
            .singleWhere((binding) => binding.channelId == 'channel-1');
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: childBefore.conversationId,
                content: 'retained linked history',
                role: MessageRole.assistant,
                status: MessageStatus.sent,
              ),
            );
        final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
          ..channelsByGateway['gateway-1'] = const [
            HermesRelayChannel(
              gatewayId: 'gateway-1',
              channelId: 'root-1',
              displayName: 'Root from base',
              archived: false,
            ),
            HermesRelayChannel(
              gatewayId: 'gateway-1',
              channelId: 'channel-1',
              displayName: 'Child from base',
              archived: false,
            ),
          ]
          ..qualifiedChannelResults.add(fallback.error);
        final session = HermesRelaySession(
          repository: repository,
          relay: relay,
          identityGuard: guard,
          topologyRefreshInterval: const Duration(days: 1),
        );
        addTearDown(
          () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
        );

        await session.start(localDeviceId: _localDeviceId);
        await Future<void>.delayed(Duration.zero);

        final child = (await db.select(db.hermesChannelBindings).get())
            .singleWhere((binding) => binding.channelId == 'channel-1');
        expect(child.displayName, 'Child from base');
        expect(
          (child.remoteParentKnown, child.remoteParentChannelId),
          (true, 'root-1'),
        );
        expect(
          (await db.select(db.messages).getSingle()).content,
          'retained linked history',
        );
        final diagnostic = _linkedTopologyFallbacks(breadcrumbs);
        expect(diagnostic, hasLength(1));
        expect(diagnostic.single.event, LogEvents.apiProviderDegraded.id);
        expect(diagnostic.single.category, 'app');
        expect(diagnostic.single.type, 'default');
        expect(diagnostic.single.data, const {
          'operation': 'hermes_linked_topology_fallback',
          'provider': 'hermes',
        });
        expect(
          jsonEncode([
            for (final breadcrumb in breadcrumbs)
              {
                'event': breadcrumb.event,
                'category': breadcrumb.category,
                'type': breadcrumb.type,
                'data': breadcrumb.data,
              },
          ]),
          isNot(contains(_privateTopologySentinel)),
        );
        expect(relay.qualifiedChannelCalls, 1);
        expect(relay.v2PageCalls, 0);
        expect(relay.v2AcknowledgedCursors, isEmpty);
        final recovery = (await repository.loadGatewayRecovery('gateway-1'))!;
        expect(
          (
            recovery.receiveCursor,
            recovery.acknowledgedCursor,
            recovery.pendingAckCursor,
          ),
          (0, 0, null),
        );
        expect(relay.sockets, hasLength(1));
      },
    );
  }

  final linkedTopologyTerminalFailures =
      <
        ({
          String name,
          HermesRelayTransportException error,
          int authorizationDepartures,
          int accountDepartures,
        })
      >[
        (
          name: 'HTTP 401',
          error: const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 401,
          ),
          authorizationDepartures: 1,
          accountDepartures: 0,
        ),
        (
          name: 'HTTP 403',
          error: const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 403,
          ),
          authorizationDepartures: 1,
          accountDepartures: 0,
        ),
        (
          name: 'account deleting',
          error: const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 409,
            code: HermesRelayErrorCode.accountDeleting,
          ),
          authorizationDepartures: 0,
          accountDepartures: 1,
        ),
      ];
  for (final failure in linkedTopologyTerminalFailures) {
    test('qualified ${failure.name} keeps its lifecycle fence', () async {
      final breadcrumbs = _captureBreadcrumbs();
      var authorizationDepartures = 0;
      var accountDepartures = 0;
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..qualifiedChannelResults.add(failure.error);
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        topologyRefreshInterval: const Duration(days: 1),
        onAuthorizationRejected: () => authorizationDepartures++,
        onAccountDeleting: () => accountDepartures++,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await session.start(localDeviceId: _localDeviceId);
      await session.waitForIdle();

      expect(authorizationDepartures, failure.authorizationDepartures);
      expect(accountDepartures, failure.accountDepartures);
      expect(_linkedTopologyFallbacks(breadcrumbs), isEmpty);
      expect(await db.select(db.hermesChannelBindings).get(), isEmpty);
      expect(relay.sockets, isEmpty);
    });
  }

  test(
    'current repeated topology hints coalesce without ACK or cursor work',
    () async {
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor());
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        topologyRefreshInterval: const Duration(days: 1),
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      final pageCalls = relay.v2PageCalls;
      final acknowledgements = relay.v2AcknowledgedCursors.length;

      for (var index = 0; index < 3; index++) {
        relay.sockets.single.controller.add(_topologyChangedFrame());
      }
      await _eventually(() => relay.qualifiedChannelCalls >= 2);
      await session.waitForIdle();

      expect(relay.qualifiedChannelCalls, 2);
      expect(relay.v2PageCalls, pageCalls);
      expect(relay.v2AcknowledgedCursors, hasLength(acknowledgements));
      expect(relay.sockets, hasLength(1));
    },
  );

  test(
    'stale qualified response cannot publish after account replacement',
    () async {
      final breadcrumbs = _captureBreadcrumbs();
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..afterQualifiedChannels = () => currentUser = 'account-two';
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );

      await expectLater(
        session.start(localDeviceId: _localDeviceId),
        throwsA(isA<SyncOwnershipException>()),
      );
      expect(await db.select(db.hermesChannelBindings).get(), isEmpty);
      expect(_linkedTopologyFallbacks(breadcrumbs), isEmpty);
    },
  );

  test('same rich profile does not reopen a live socket', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    await session.synchronizeNow();
    await session.waitForIdle();

    expect(relay.capabilityPutCalls, 2);
    expect(
      relay.operations.where((operation) => operation == 'open-rich-live'),
      hasLength(1),
      reason: relay.operations.join(', '),
    );
    expect(relay.sockets, hasLength(1));
  });

  test('runtime dispatch sends replies only through the rich action', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final conversationId = await repository.findConversationId(
      gatewayId: 'gateway-1',
      channelId: 'channel-1',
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
          text: 'target',
          createdAt: DateTime.utc(2026, 9, 7),
        ),
      ],
    );
    final target = await db.select(db.messages).getSingle();
    await repository.queueReply(
      conversationId: conversationId!,
      targetLocalMessageId: target.id,
      text: 'reply',
    );
    await _eventually(() => relay.richReplyCalls == 1);
    await session.waitForIdle();

    expect(relay.richReplyTargets, ['target-relay']);
    expect(relay.v2SubmitCalls, 0);
  });

  for (final staleAdmission in [
    (
      name: 'device generation',
      code: HermesRelayErrorCode.deviceGenerationMismatch,
      nextGeneration: '33333333-3333-4333-8333-333333333333',
      nextRevision: 4,
    ),
    (
      name: 'capability profile',
      code: HermesRelayErrorCode.staleCapabilityProfile,
      nextGeneration: '22222222-2222-4222-8222-222222222222',
      nextRevision: 5,
    ),
  ]) {
    test('stale reply ${staleAdmission.name} retries the original under the '
        'refreshed admission', () async {
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false
        ..richReplyErrors.add(
          HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 409,
            code: staleAdmission.code,
          ),
        )
        ..blockNextRichReply();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        outboxRetryDelays: const [Duration.zero],
      );
      addTearDown(() async {
        relay.releaseRichReply();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final target = await _seedReplyTarget(repository, db);
      final reply = await repository.queueReply(
        conversationId: target.conversationId,
        targetLocalMessageId: target.localMessageId,
        text: 'same reply body',
      );
      await relay.richReplyEntered!.future;

      relay.deviceGenerationByGateway['gateway-1'] =
          staleAdmission.nextGeneration;
      if (staleAdmission.nextRevision != 4) {
        relay.capabilityProfiles.add(
          _capabilityProfile(
            deviceId: '11111111-1111-4111-8111-111111111111',
            generation: staleAdmission.nextGeneration,
            revision: staleAdmission.nextRevision,
            capabilities: hermesDesiredOptionalCapabilities(_richDescriptor()),
          ),
        );
      }
      await session.synchronizeNow();
      relay.releaseRichReply();
      await _eventually(() => relay.richReplyCalls == 2);
      await session.waitForIdle();

      expect(relay.richReplyDeviceGenerations, [
        '22222222-2222-4222-8222-222222222222',
        staleAdmission.nextGeneration,
      ]);
      expect(relay.richReplyCapabilityRevisions, [
        4,
        staleAdmission.nextRevision,
      ]);
      expect(relay.richReplyClientMessageIds, [
        reply.clientMessageId,
        reply.clientMessageId,
      ]);
      expect(relay.richReplyTargets, ['target-relay', 'target-relay']);
      expect(relay.richReplyTexts, ['same reply body', 'same reply body']);
      expect(
        (await db.select(db.messages).get())
            .singleWhere((message) => message.id == reply.localMessageId)
            .status,
        MessageStatus.sent,
      );
    });
  }

  test(
    'stale reply finish after account change leaves no successor work',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..blockNextFinishAfterCommit();
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false
        ..richReplyErrors.add(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 409,
            code: HermesRelayErrorCode.deviceGenerationMismatch,
          ),
        )
        ..blockNextRichReply();
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
        outboxRetryDelays: const [Duration(hours: 1)],
        topologyRefreshInterval: const Duration(days: 1),
      );
      addTearDown(() async {
        relay.releaseRichReply();
        blockingRepository.releaseBlockedFinish();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final target = await _seedReplyTarget(repository, db);
      final reply = await repository.queueReply(
        conversationId: target.conversationId,
        targetLocalMessageId: target.localMessageId,
        text: 'must stay with the old account',
      );
      await relay.richReplyEntered!.future;

      relay.deviceGenerationByGateway['gateway-1'] =
          '33333333-3333-4333-8333-333333333333';
      relay.releaseRichReply();
      await blockingRepository.finishCommitted!.future;
      final committed = await db.select(db.hermesOutboxItems).getSingle();
      expect(committed.state, HermesOutboxState.backoff);
      await _eventually(() => blockingRepository.claimCalls >= 2);

      final registrationCalls = relay.v2RegistrationCalls;
      final profileGetCalls = relay.capabilityGetCalls;
      final profilePutCalls = relay.capabilityPutCalls;
      currentUser = 'account-two';
      blockingRepository.releaseBlockedFinish();
      await session.waitForIdle().timeout(const Duration(seconds: 1));

      expect(relay.sockets.single.isClosed, isTrue);
      expect(relay.richReplyCalls, 1);
      expect(blockingRepository.finishOutboxAttemptCalls, 1);
      expect(relay.v2RegistrationCalls, registrationCalls);
      expect(relay.capabilityGetCalls, profileGetCalls);
      expect(relay.capabilityPutCalls, profilePutCalls);
      final retained = await db.select(db.hermesOutboxItems).getSingle();
      expect(retained.state, HermesOutboxState.backoff);
      expect(retained.attemptFence, committed.attemptFence);
      expect(
        (await db.select(db.messages).get())
            .singleWhere((message) => message.id == reply.localMessageId)
            .status,
        MessageStatus.sending,
      );
    },
  );

  test(
    'stale reply generation recovers after finish commit for same account',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..blockNextFinishAfterCommit();
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false
        ..richReplyErrors.add(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 409,
            code: HermesRelayErrorCode.deviceGenerationMismatch,
          ),
        )
        ..blockNextRichReply();
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
        outboxRetryDelays: const [Duration.zero],
        topologyRefreshInterval: const Duration(days: 1),
      );
      addTearDown(() async {
        relay.releaseRichReply();
        blockingRepository.releaseBlockedFinish();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final target = await _seedReplyTarget(repository, db);
      final reply = await repository.queueReply(
        conversationId: target.conversationId,
        targetLocalMessageId: target.localMessageId,
        text: 'same generation reply body',
      );
      await relay.richReplyEntered!.future;

      relay.deviceGenerationByGateway['gateway-1'] =
          '33333333-3333-4333-8333-333333333333';
      relay.releaseRichReply();
      await blockingRepository.finishCommitted!.future;
      final registrationCalls = relay.v2RegistrationCalls;
      final profileGetCalls = relay.capabilityGetCalls;
      blockingRepository.releaseBlockedFinish();

      await _eventually(() => relay.richReplyCalls == 2);
      await session.waitForIdle().timeout(const Duration(seconds: 1));

      expect(relay.v2RegistrationCalls, registrationCalls + 1);
      expect(relay.capabilityGetCalls, profileGetCalls + 1);
      expect(relay.richReplyDeviceGenerations, [
        '22222222-2222-4222-8222-222222222222',
        '33333333-3333-4333-8333-333333333333',
      ]);
      expect(relay.richReplyCapabilityRevisions, [4, 4]);
      expect(relay.richReplyClientMessageIds, [
        reply.clientMessageId,
        reply.clientMessageId,
      ]);
      expect(relay.richReplyTargets, ['target-relay', 'target-relay']);
      expect(relay.richReplyTexts, [
        'same generation reply body',
        'same generation reply body',
      ]);
      expect(relay.submittedIds, isEmpty);
      expect(relay.v2SubmitCalls, 0);
      expect(
        (await db.select(db.messages).get()).where(
          (message) => message.content == 'same generation reply body',
        ),
        hasLength(1),
      );
      expect(
        (await db.select(db.hermesMessageBindings).get()).where(
          (binding) => binding.clientMessageId == reply.clientMessageId,
        ),
        hasLength(1),
      );
      expect(
        (await db.select(db.messages).get())
            .singleWhere((message) => message.id == reply.localMessageId)
            .status,
        MessageStatus.sent,
      );
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  test('stale reply profile autonomously refreshes and retries', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..richReplyErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 409,
          code: HermesRelayErrorCode.staleCapabilityProfile,
        ),
      )
      ..blockNextRichReply();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      outboxRetryDelays: const [Duration.zero],
      topologyRefreshInterval: const Duration(days: 1),
    );
    addTearDown(() async {
      relay.releaseRichReply();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final target = await _seedReplyTarget(repository, db);
    final reply = await repository.queueReply(
      conversationId: target.conversationId,
      targetLocalMessageId: target.localMessageId,
      text: 'same profile reply body',
    );
    await relay.richReplyEntered!.future;

    relay.capabilityProfiles.add(
      _capabilityProfile(
        deviceId: '11111111-1111-4111-8111-111111111111',
        generation: '22222222-2222-4222-8222-222222222222',
        revision: 5,
        capabilities: hermesDesiredOptionalCapabilities(_richDescriptor()),
      ),
    );
    final registrationCalls = relay.v2RegistrationCalls;
    final profileGetCalls = relay.capabilityGetCalls;
    final profilePutCalls = relay.capabilityPutCalls;
    relay.releaseRichReply();

    await _eventually(() => relay.richReplyCalls == 2);
    await session.waitForIdle().timeout(const Duration(seconds: 1));

    expect(relay.v2RegistrationCalls, registrationCalls + 1);
    expect(relay.capabilityGetCalls, profileGetCalls + 1);
    expect(relay.capabilityPutCalls, profilePutCalls + 1);
    expect(relay.richReplyDeviceGenerations, [
      '22222222-2222-4222-8222-222222222222',
      '22222222-2222-4222-8222-222222222222',
    ]);
    expect(relay.richReplyCapabilityRevisions, [4, 5]);
    expect(relay.richReplyClientMessageIds, [
      reply.clientMessageId,
      reply.clientMessageId,
    ]);
    expect(relay.richReplyTargets, ['target-relay', 'target-relay']);
    expect(relay.richReplyTexts, [
      'same profile reply body',
      'same profile reply body',
    ]);
    expect(relay.submittedIds, isEmpty);
    expect(relay.v2SubmitCalls, 0);
    expect(
      (await db.select(db.messages).get()).where(
        (message) => message.content == 'same profile reply body',
      ),
      hasLength(1),
    );
    expect(
      (await db.select(db.hermesMessageBindings).get()).where(
        (binding) => binding.clientMessageId == reply.clientMessageId,
      ),
      hasLength(1),
    );
    expect(
      (await db.select(db.messages).get())
          .singleWhere((message) => message.id == reply.localMessageId)
          .status,
      MessageStatus.sent,
    );
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test('a claim dropped when its gateway stops being ready is requeued and '
      'sent once after recovery', () async {
    final blockingRepository = _BlockingRepository(repository);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..richReplyErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 409,
          code: HermesRelayErrorCode.staleCapabilityProfile,
        ),
      )
      ..blockNextRichReply();
    relay.channelsByGateway['gateway-1']!.add(
      const HermesRelayChannel(
        gatewayId: 'gateway-1',
        channelId: 'channel-2',
        displayName: 'Second helper',
        archived: false,
      ),
    );
    final session = HermesRelaySession(
      repository: blockingRepository,
      relay: relay,
      identityGuard: guard,
      outboxRetryDelays: const [Duration.zero],
      topologyRefreshInterval: const Duration(days: 1),
    );
    addTearDown(() async {
      relay.releaseRichReply();
      blockingRepository.releaseBlockedClaim();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final target = await _seedReplyTarget(repository, db);
    await repository.queueReply(
      conversationId: target.conversationId,
      targetLocalMessageId: target.localMessageId,
      text: 'reply that finds a stale profile',
    );
    await relay.richReplyEntered!.future;

    // Claim the second channel's text, then hold the claim open while the
    // stale reply marks the gateway not ready.
    blockingRepository.blockNextClaimAfterCommit();
    final text = await repository.queueText(
      conversationId: (await repository.findConversationId(
        gatewayId: 'gateway-1',
        channelId: 'channel-2',
      ))!,
      text: 'claimed while the gateway stops being ready',
    );
    await blockingRepository.claimCommitted!.future;
    relay.capabilityProfiles.add(
      _capabilityProfile(
        deviceId: '11111111-1111-4111-8111-111111111111',
        generation: '22222222-2222-4222-8222-222222222222',
        revision: 5,
        capabilities: hermesDesiredOptionalCapabilities(_richDescriptor()),
      ),
    );
    final gatewayLists = relay.operations
        .where((operation) => operation == 'list-gateways')
        .length;
    relay.releaseRichReply();
    // The stale reply clears readiness, then asks topology to refresh.
    await _eventually(
      () =>
          relay.operations
              .where((operation) => operation == 'list-gateways')
              .length >
          gatewayLists,
    );
    expect(relay.v2SubmitCalls, 0);

    blockingRepository.releaseBlockedClaim();
    await _eventually(() => relay.richReplyCalls == 2);
    await session.waitForIdle().timeout(const Duration(seconds: 1));

    expect(relay.v2SubmittedClientMessageIds, [text.clientMessageId]);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    expect(
      (await db.select(db.messages).get())
          .singleWhere((message) => message.id == text.localMessageId)
          .status,
      MessageStatus.sent,
    );
  });

  test('unavailable reply cannot retry; generic rejection can', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..richReplyErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 409,
          code: HermesRelayErrorCode.replyTargetUnavailable,
        ),
      )
      ..richReplyErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 422,
        ),
      );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(() async {
      relay.releaseRichReply();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final conversationId = await repository.findConversationId(
      gatewayId: 'gateway-1',
      channelId: 'channel-1',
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
          text: 'target',
          createdAt: DateTime.utc(2026, 9, 7),
        ),
      ],
    );
    final target = await db.select(db.messages).getSingle();

    final unavailable = await repository.queueReply(
      conversationId: conversationId!,
      targetLocalMessageId: target.id,
      text: 'missing target',
    );
    await _eventually(() => relay.richReplyCalls == 1);
    await session.waitForIdle();
    var delivery = await repository
        .watchConversationDelivery(conversationId)
        .first;
    expect(delivery.messages[unavailable.localMessageId]?.canRetry, isFalse);
    final unavailableBefore = await db.select(db.hermesOutboxItems).getSingle();
    final unavailableBinding =
        await (db.select(db.hermesMessageBindings)..where(
              (binding) =>
                  binding.localMessageId.equals(unavailable.localMessageId),
            ))
            .getSingle();
    final unavailableTarget =
        await (db.select(db.hermesMessageRichStates)..where(
              (state) => state.messageBindingId.equals(unavailableBinding.id),
            ))
            .getSingle();

    await expectLater(
      repository.retryMessage(unavailable.localMessageId),
      throwsA(
        isA<HermesMessengerException>().having(
          (error) => error.reason,
          'reason',
          HermesMessengerFailure.replyTargetUnavailable,
        ),
      ),
    );
    await session.waitForIdle();
    final unavailableAfter = await db.select(db.hermesOutboxItems).getSingle();
    expect(unavailableAfter.state, unavailableBefore.state);
    expect(unavailableAfter.attemptFence, unavailableBefore.attemptFence);
    expect(unavailableAfter.reasonCode, unavailableBefore.reasonCode);
    expect(
      (await db.select(db.hermesMessageRichStates).getSingle())
          .replyToRelayMessageId,
      unavailableTarget.replyToRelayMessageId,
    );
    expect(relay.richReplyCalls, 1);

    final generic = await repository.queueReply(
      conversationId: conversationId,
      targetLocalMessageId: target.id,
      text: 'generic rejection',
    );
    await _eventually(() => relay.richReplyCalls == 2);
    await session.waitForIdle();

    delivery = await repository.watchConversationDelivery(conversationId).first;
    expect(delivery.messages[generic.localMessageId]?.canRetry, isTrue);
    await repository.retryMessage(generic.localMessageId);
    await _eventually(() => relay.richReplyCalls == 3);
    await session.waitForIdle();

    expect(relay.richReplyClientMessageIds, [
      unavailable.clientMessageId,
      generic.clientMessageId,
      generic.clientMessageId,
    ]);
    expect(relay.richReplyTargets, [
      'target-relay',
      'target-relay',
      'target-relay',
    ]);
    final remaining = await db.select(db.hermesOutboxItems).getSingle();
    expect(remaining.reasonCode, HermesOutboxReasonCode.replyTargetUnavailable);
  });

  test('terminal-only state keeps an exact late rich acceptance', () async {
    final authority = HermesAccountAuthority();
    repository = DriftHermesMessengerRepository(
      db,
      accountAuthority: authority,
    );
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..blockNextRichReply();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      accountAuthority: authority,
    );
    addTearDown(() async {
      relay.releaseRichReply();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final target = await _seedReplyTarget(repository, db);
    final reply = await repository.queueReply(
      conversationId: target.conversationId,
      targetLocalMessageId: target.localMessageId,
      text: 'admitted before terminal state',
    );
    await relay.richReplyEntered!.future;

    authority.observeTerminalAccount();
    relay.releaseRichReply();
    await session.waitForIdle();

    expect(
      (await db.select(db.messages).get())
          .singleWhere((message) => message.id == reply.localMessageId)
          .status,
      MessageStatus.sent,
    );
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  for (final statusCode in [401, 403]) {
    test('rich reply HTTP $statusCode fences its late result', () async {
      var authorizationDepartures = 0;
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false
        ..richReplyErrors.add(
          HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: statusCode,
          ),
        );
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        onAuthorizationRejected: () => authorizationDepartures++,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final target = await _seedReplyTarget(repository, db);
      final reply = await repository.queueReply(
        conversationId: target.conversationId,
        targetLocalMessageId: target.localMessageId,
        text: 'must remain unconfirmed',
      );

      await _eventually(() => authorizationDepartures == 1);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);

      expect(relay.richReplyCalls, 1);
      expect(
        (await db.select(db.messages).get())
            .singleWhere((message) => message.id == reply.localMessageId)
            .status,
        MessageStatus.sending,
      );
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.attempting,
      );
    });
  }

  test('changed partition denies a late successful rich reply', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..blockNextRichReply();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(() async {
      relay.releaseRichReply();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final target = await _seedReplyTarget(repository, db);
    final reply = await repository.queueReply(
      conversationId: target.conversationId,
      targetLocalMessageId: target.localMessageId,
      text: 'belongs to the old partition',
    );
    await relay.richReplyEntered!.future;

    currentUser = 'account-two';
    relay.releaseRichReply();
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);

    expect(
      (await db.select(db.messages).get())
          .singleWhere((message) => message.id == reply.localMessageId)
          .status,
      MessageStatus.sending,
    );
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.attempting,
    );
  });

  test('pre-HTTP missing bearer stays a temporary rich failure', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..richReplyErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.unauthenticated,
        ),
      );
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      outboxRetryDelays: const [Duration(hours: 1)],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final target = await _seedReplyTarget(repository, db);
    await repository.queueReply(
      conversationId: target.conversationId,
      targetLocalMessageId: target.localMessageId,
      text: 'retry after bearer returns',
    );
    await session.waitForIdle();

    final item = await db.select(db.hermesOutboxItems).getSingle();
    expect(item.state, HermesOutboxState.backoff);
    expect(item.reasonCode, HermesOutboxReasonCode.networkUnavailable);
  });

  // A topology pass pauses the live socket; hints that arrive meanwhile are
  // replayed on resume and must age from their arrival, not from the replay.
  for (final replay in [
    (name: 'drops', age: const Duration(seconds: 10), shows: false),
    (name: 'keeps', age: const Duration(seconds: 2), shows: true),
  ]) {
    test('topology quiesce ${replay.name} a replayed typing hint '
        'aged ${replay.age.inSeconds}s', () async {
      var clock = DateTime.utc(2026, 9, 23, 12);
      final store = HermesTransientStatusStore(
        now: () => clock,
        // The expiry never runs: a stalled host must not clear a hint mid-test.
        timerFactory: (delay, _) => Timer(delay, () {}),
      );
      addTearDown(store.dispose);
      final blockingRepository = _BlockingRepository(repository);
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
        now: () => clock,
        transientStatusSink: store,
        topologyRefreshInterval: const Duration(days: 1),
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      await session.waitForIdle();
      final values = <HermesTransientStatus?>[];
      final subscription = store
          .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
          .listen(values.add);
      addTearDown(subscription.cancel);

      blockingRepository.blockNextTopologyAfterCommit();
      // Release first even if an assertion fails, so disposal can drain.
      addTearDown(blockingRepository.releaseBlockedTopology);
      final pass = session.synchronizeNow();
      await blockingRepository.topologyCommitted!.future;
      final arrivedAt = clock;
      relay.sockets.single.controller.add(
        _transientFrame('typing', arrivedAt.add(hermesTransientStatusTtl)),
      );
      await pumpEventQueue();
      expect(values.whereType<HermesTransientStatus>(), isEmpty);

      clock = clock.add(replay.age);
      blockingRepository.releaseBlockedTopology();
      await pass;
      await session.waitForIdle();
      await pumpEventQueue();

      expect(relay.sockets, hasLength(1));
      expect(relay.sockets.single.isClosed, isFalse);
      if (replay.shows) {
        expect(values.last?.kind, HermesTransientStatusKind.typing);
        expect(values.last?.expiresAt, arrivedAt.add(hermesTransientStatusTtl));
      } else {
        expect(values.whereType<HermesTransientStatus>(), isEmpty);
        expect(values.last, equals(null));
      }
    });
  }

  test('rich reconnect keeps typing live while catch-up is blocked', () async {
    var clock = DateTime.utc(2026, 9, 19);
    final logs = _captureBreadcrumbs();
    final store = HermesTransientStatusStore(
      now: () => clock,
      // The expiry never runs: a stalled host must not clear a hint mid-test.
      timerFactory: (delay, _) => Timer(delay, () {}),
    );
    addTearDown(store.dispose);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor());
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      now: () => clock,
      transientStatusSink: store,
      reconnectDelays: const [Duration.zero],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: _localDeviceId);
    logs.clear();
    final values = <HermesTransientStatus?>[];
    final subscription = store
        .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
        .listen(values.add);
    addTearDown(subscription.cancel);
    relay.blockNextV2Page();
    // Release first even if an assertion fails, so disposal can drain recovery.
    addTearDown(relay.releaseV2Page);
    await relay.sockets.first.controller.close();
    await relay.v2PageEntered!.future;
    clock = clock.add(const Duration(seconds: 30));
    expect(relay.sockets, hasLength(2));
    final pagesWhileBlocked = relay.richPageCalls;
    relay.sockets.last.controller.add({'type': 'event', 'event': {}});
    relay.sockets.last.controller.add({'type': 'event', 'event': {}});
    relay.sockets.last.controller.add(
      _transientFrame('typing', clock.add(const Duration(seconds: 6))),
    );
    await _eventually(() => values.isNotEmpty && values.last != null);
    expect(values.last!.kind, HermesTransientStatusKind.typing);
    expect(relay.richPageCalls, pagesWhileBlocked);
    relay.releaseV2Page();
    await session.waitForIdle();
    expect(relay.richPageCalls, pagesWhileBlocked + 1);
    await pumpEventQueue();
    await session.waitForIdle();
    expect(relay.richPageCalls, pagesWhileBlocked + 1);
    expect(
      relay.operations.where((op) => op.startsWith('page-rich-')),
      hasLength(pagesWhileBlocked + 1),
    );
    final socketLogs = logs
        .where((log) => log.event == LogEvents.apiHermesLiveSocketOk.id)
        .toList();
    expect(socketLogs.map((log) => log.data?['operation']), [
      'live_socket_attach',
      'live_socket_ready',
    ]);
    expect(socketLogs.first.data?['blindMs'], '0');
    expect(socketLogs.last.data?['blindMs'], '0');
    expect(socketLogs.last.data?['catchUpMs'], '30000');
  });

  group('an agent answer and the typing row', () {
    const generation = '22222222-2222-4222-8222-222222222222';
    late DateTime clock;
    late HermesTransientStatusStore store;
    late _VersionedFakeRelay relay;
    late HermesRelaySession session;
    late List<HermesTransientStatus?> values;

    Future<void> open() async {
      clock = DateTime.utc(2026, 11, 19, 12);
      store = HermesTransientStatusStore(
        now: () => clock,
        // The expiry never runs: a stalled host must not clear a hint mid-test.
        timerFactory: (delay, _) => Timer(delay, () {}),
      );
      addTearDown(store.dispose);
      relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        now: () => clock,
        transientStatusSink: store,
        reconnectDelays: const [Duration.zero],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      await session.waitForIdle();
      values = <HermesTransientStatus?>[];
      final subscription = store
          .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
          .listen(values.add);
      addTearDown(subscription.cancel);
    }

    Future<void> typing() async {
      final before = values.length;
      relay.sockets.last.controller.add(
        _transientFrame('typing', clock.add(hermesTransientStatusTtl)),
      );
      await _eventually(() => values.length > before);
      expect(values.last?.kind, HermesTransientStatusKind.typing);
    }

    Future<void> receive(
      int sequence, {
      String direction = 'hermes_to_app',
    }) async {
      relay.richPageResults.add(
        _v2EventsPage(
          gatewayId: 'gateway-1',
          generation: generation,
          afterCursor: sequence - 1,
          throughCursor: sequence,
          direction: direction,
        ),
      );
      relay.sockets.last.controller.add({'type': 'event', 'event': {}});
      await _eventually(() => relay.v2AcknowledgedCursors.contains(sequence));
      await session.waitForIdle();
    }

    test('an agent answer ends the typing row at once', () async {
      await open();
      await typing();
      await receive(1);
      // The clock never moves: only the answer can end the row here.
      expect(values.last, equals(null));
      final messages = await db.select(db.messages).get();
      expect(messages.map((m) => m.content), contains('repair event 1'));
    });

    test("the person's own message does not end the typing row", () async {
      await open();
      await typing();
      await receive(1, direction: 'app_to_hermes');
      expect(values.last?.kind, HermesTransientStatusKind.typing);
    });

    test('a keep-alive after the answer shows typing again', () async {
      await open();
      await typing();
      await receive(1);
      expect(values.last, equals(null));
      await typing();
      await session.waitForIdle();
      expect(values.last?.kind, HermesTransientStatusKind.typing);
    });

    test('an answer clear logs answer_clear, content-free', () async {
      await open();
      final logs = _captureBreadcrumbs();
      await typing();
      clock = clock.add(const Duration(seconds: 2));
      await receive(1);
      final eventId = LogEvents.apiHermesLiveTransientOk.id;
      final cleared = logs
          .where(
            (log) =>
                log.event == eventId &&
                log.data?['operation'] == 'answer_clear',
          )
          .toList();
      expect(cleared, hasLength(1));
      expect(cleared.single.data, {
        'operation': 'answer_clear',
        'provider': 'hermes',
        'kind': 'typing',
        'gapMs': '2000',
      });
    });

    test('an answer with no row showing logs no answer_clear', () async {
      await open();
      final logs = _captureBreadcrumbs();
      await receive(1);
      await typing();
      // Past the TTL the row has already gone, even before its timer fires.
      clock = clock.add(const Duration(seconds: 7));
      await receive(2);
      expect(values.last, equals(null));
      expect(
        logs.where((log) => log.data?['operation'] == 'answer_clear'),
        isEmpty,
      );
    });

    test('typing that arrives while the answer loads stays on', () async {
      await open();
      await typing();
      relay.richPageResults.add(
        _v2EventsPage(
          gatewayId: 'gateway-1',
          generation: generation,
          afterCursor: 0,
          throughCursor: 1,
        ),
      );
      relay.blockNextV2Page();
      addTearDown(relay.releaseV2Page);
      relay.sockets.last.controller.add({'type': 'event', 'event': {}});
      await relay.v2PageEntered!.future;
      clock = clock.add(const Duration(seconds: 2));
      // Sent after the page's answer: the agent is still at work.
      await typing();
      relay.releaseV2Page();
      await _eventually(() => relay.v2AcknowledgedCursors.contains(1));
      await session.waitForIdle();
      expect(values.last?.kind, HermesTransientStatusKind.typing);
      expect(values.last?.expiresAt, clock.add(hermesTransientStatusTtl));
    });

    test(
      'an old answer in the reconnect backlog keeps newer typing on',
      () async {
        await open();
        relay.richPageResults.add(
          _v2EventsPage(
            gatewayId: 'gateway-1',
            generation: generation,
            afterCursor: 0,
            throughCursor: 1,
          ),
        );
        relay.blockNextV2Page();
        addTearDown(relay.releaseV2Page);
        await relay.sockets.first.controller.close();
        await relay.v2PageEntered!.future;
        expect(relay.sockets, hasLength(2));
        clock = clock.add(const Duration(seconds: 30));
        await typing();
        relay.releaseV2Page();
        await _eventually(() => relay.v2AcknowledgedCursors.contains(1));
        await session.waitForIdle();
        expect(values.last?.kind, HermesTransientStatusKind.typing);
        // The next keep-alive keeps the row on, and a later answer ends it.
        clock = clock.add(const Duration(seconds: 2));
        await typing();
        await receive(2);
        expect(values.last, equals(null));
      },
    );

    test('a repaired page with an agent answer leaves the row on', () async {
      await _seedV2Pending(repository, throughCursor: 2);
      final fixedNow = DateTime.utc(2026, 11, 19, 12);
      final repairStore = HermesTransientStatusStore(
        now: () => fixedNow,
        // The expiry never runs: a stalled host must not clear a hint mid-test.
        timerFactory: (delay, _) => Timer(delay, () {}),
      );
      addTearDown(repairStore.dispose);
      final repairRelay = _VersionedFakeRelay()
        ..v2AckErrors.add(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            code: HermesRelayErrorCode.invalidAckCursor,
          ),
        )
        ..v2PageResults.add(
          _v2EventsPage(
            gatewayId: 'gateway-1',
            generation: generation,
            afterCursor: 0,
            throughCursor: 2,
          ),
        );
      // Socket attach and replacement reset rows; only a clear ends one early.
      final clears = <HermesTransientStatusClear>[];
      final subscription = repairStore.events.listen((event) {
        if (event is HermesTransientStatusClear) clears.add(event);
      });
      addTearDown(subscription.cancel);
      final repairSession = HermesRelaySession(
        repository: repository,
        relay: repairRelay,
        identityGuard: guard,
        now: () => fixedNow,
        transientStatusSink: repairStore,
      );
      addTearDown(
        () => repairSession.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      repairRelay.blockNextV2Page();
      addTearDown(repairRelay.releaseV2Page);
      final started = repairSession.start(localDeviceId: _localDeviceId);
      await repairRelay.v2PageEntered!.future;
      repairStore.accept(
        HermesTransientStatusActive(
          gatewayId: 'gateway-1',
          channelId: 'channel-1',
          kind: HermesTransientStatusKind.typing,
          expiresAt: fixedNow.add(hermesTransientStatusTtl),
        ),
      );
      repairRelay.releaseV2Page();
      await started;
      await repairSession.waitForIdle();
      final snapshot = await repository.loadGatewayRecovery('gateway-1');
      expect(snapshot!.acknowledgedCursor, 2);
      expect(clears, isEmpty);
    });
  });

  test('rich reconnect closes early socket when catch-up throws', () async {
    final clock = DateTime.utc(2026, 9, 19);
    final store = HermesTransientStatusStore(
      now: () => clock,
      // The expiry never runs: a stalled host must not clear a hint mid-test.
      timerFactory: (delay, _) => Timer(delay, () {}),
    );
    addTearDown(store.dispose);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor());
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      now: () => clock,
      transientStatusSink: store,
      reconnectDelays: const [Duration.zero],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: _localDeviceId);
    final values = <HermesTransientStatus?>[];
    final subscription = store
        .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
        .listen(values.add);
    addTearDown(subscription.cancel);
    relay.blockNextV2Page();
    addTearDown(relay.releaseV2Page);
    await relay.sockets.first.controller.close();
    await relay.v2PageEntered!.future;
    final early = relay.sockets.last;
    early.controller.add(
      _transientFrame('typing', clock.add(const Duration(seconds: 6))),
    );
    early.controller.add({'type': 'event', 'event': {}});
    await _eventually(() => values.isNotEmpty && values.last != null);
    relay.richPageResults.add(StateError('catch-up failed'));
    relay.releaseV2Page();
    await session.waitForIdle();
    expect(early.isClosed, isTrue);
    expect(values.last, null);
    final pages = relay.richPageCalls;
    await pumpEventQueue();
    expect(relay.richPageCalls, pages);
  });

  for (final failure in ['error', 'done', 'both']) {
    final doubleFailure = failure == 'both';
    test(
      'rich reconnect ${doubleFailure ? 'awaits both failures' : 'bounds stuck close $failure'}',
      () async {
        final clock = DateTime.utc(2026, 9, 19);
        final store = HermesTransientStatusStore(
          now: () => clock,
          // The expiry never runs: a stalled host must not clear a hint mid-test.
          timerFactory: (delay, _) => Timer(delay, () {}),
        );
        addTearDown(store.dispose);
        final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
          ..syncSocketFrames = true;
        final session = HermesRelaySession(
          repository: repository,
          relay: relay,
          identityGuard: guard,
          now: () => clock,
          transientStatusSink: store,
          reconnectDelays: const [Duration.zero],
        );
        addTearDown(
          () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
        );
        await session.start(localDeviceId: _localDeviceId);
        final values = <HermesTransientStatus?>[];
        final subscription = store
            .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
            .listen(values.add);
        addTearDown(subscription.cancel);
        relay.blockNextV2Page();
        addTearDown(relay.releaseV2Page);
        await relay.sockets.first.controller.close();
        await relay.v2PageEntered!.future;
        final early = relay.sockets.last;
        early.closeEntered = Completer<void>();
        early.closeRelease = Completer<void>();
        addTearDown(() {
          if (!early.closeRelease!.isCompleted) early.closeRelease!.complete();
        });
        if (failure == 'done') {
          await early.controller.close();
          relay.releaseV2Page();
          await early.closeEntered!.future;
        } else {
          if (doubleFailure) early.controller.add({'type': 'invalid'});
          early.controller.addError(StateError('socket failed'));
          await early.closeEntered!.future;
          relay.releaseV2Page();
        }
        await pumpEventQueue();
        if (doubleFailure) {
          expect(relay.sockets, hasLength(2));
          early.closeRelease!.complete();
        } else {
          // The old transport may never settle, but recovery has a finite budget.
          await _eventually(() => relay.sockets.length == 3, attempts: 5000);
          early.closeRelease!.complete();
        }
        await session.waitForIdle();
        expect(relay.sockets, hasLength(3));
        relay.sockets.last.controller.add(
          _transientFrame('typing', clock.add(const Duration(seconds: 6))),
        );
        await _eventually(() => values.isNotEmpty && values.last != null);
        final pages = relay.richPageCalls;
        relay.sockets.last.controller.add({'type': 'event', 'event': {}});
        await _eventually(() => relay.richPageCalls == pages + 1);
        await session.waitForIdle();
        expect(relay.sockets, hasLength(3));
      },
    );
  }

  test('rich reconnect gates submit and wake ACK until activation', () async {
    final logs = _captureBreadcrumbs();
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor());
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      reconnectDelays: const [Duration.zero],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: _localDeviceId);
    logs.clear();
    relay.blockNextV2Page();
    addTearDown(relay.releaseV2Page);
    await relay.sockets.first.controller.close();
    await relay.v2PageEntered!.future;
    final channel = await db.select(db.hermesChannelBindings).getSingle();
    await repository.queueText(
      conversationId: channel.conversationId,
      text: 'wait for activation',
    );
    relay.sockets.last.controller.add({'type': 'event', 'event': {}});
    await pumpEventQueue();
    expect(relay.v2SubmitCalls, 0);
    expect(relay.v2AcknowledgedCursors, isEmpty);
    void requireReady() => expect(
      logs.where((log) => log.data?['operation'] == 'live_socket_ready'),
      hasLength(1),
    );
    relay.onV2Submit = requireReady;
    relay.onV2Ack = requireReady;
    // Only the replayed wake sees this event. Recovery's own ACKs keep their
    // existing order before activation; steady-state ACKs must wait.
    relay.afterRichPage = () {
      relay.afterRichPage = null;
      relay.richPageResults.add(
        _v2EventsPage(
          gatewayId: 'gateway-1',
          generation: '22222222-2222-4222-8222-222222222222',
          afterCursor: 0,
          throughCursor: 1,
        ),
      );
    };
    relay.releaseV2Page();
    await session.waitForIdle();
    expect(relay.v2SubmitCalls, 1);
    expect(relay.v2AcknowledgedCursors, [1]);
  });

  for (final terminalError in [
    const HermesRelayTransportException(
      HermesRelayTransportFailure.unauthenticated,
      statusCode: 401,
    ),
    const HermesRelayTransportException(
      HermesRelayTransportFailure.networkUnavailable,
      code: HermesRelayErrorCode.accountDeleting,
    ),
  ]) {
    test(
      'rich reconnect does not replace a terminal early socket ${terminalError.statusCode}',
      () async {
        final relay = _VersionedFakeRelay(descriptor: _richDescriptor());
        final session = HermesRelaySession(
          repository: repository,
          relay: relay,
          identityGuard: guard,
          reconnectDelays: const [Duration.zero],
        );
        addTearDown(
          () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
        );
        await session.start(localDeviceId: _localDeviceId);
        relay.blockNextV2Page();
        addTearDown(relay.releaseV2Page);
        await relay.sockets.first.controller.close();
        await relay.v2PageEntered!.future;
        relay.sockets.last.controller.addError(terminalError);
        await pumpEventQueue();
        relay.releaseV2Page();
        await session.waitForIdle();
        expect(relay.sockets, hasLength(2));
        expect(relay.sockets.last.isClosed, isTrue);
      },
    );
  }

  test('rich reconnect reuses the socket attached before catch-up', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor());
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      reconnectDelays: const [Duration.zero],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: _localDeviceId);
    relay.operations.clear();
    relay.blockNextV2Page();
    addTearDown(relay.releaseV2Page);
    await relay.sockets.first.controller.close();
    await relay.v2PageEntered!.future;
    expect(relay.sockets, hasLength(2));
    final earlySocket = relay.sockets.last;
    relay.releaseV2Page();
    await session.waitForIdle();

    expect(relay.sockets, hasLength(2));
    expect(earlySocket.isClosed, isFalse);
    expect(
      relay.operations.where((operation) => operation == 'open-rich-live'),
      hasLength(1),
    );
    expect(
      relay.operations.indexOf('open-rich-live'),
      lessThan(relay.operations.indexOf('page-rich-gateway-1-0')),
    );
  });

  for (final failsWithError in [false, true]) {
    test(
      'rich reconnect repairs early socket ${failsWithError ? 'error' : 'done'}',
      () async {
        var clock = DateTime.utc(2026, 9, 19);
        final store = HermesTransientStatusStore(
          now: () => clock,
          // The expiry never runs: a stalled host must not clear a hint mid-test.
          timerFactory: (delay, _) => Timer(delay, () {}),
        );
        addTearDown(store.dispose);
        final relay = _VersionedFakeRelay(descriptor: _richDescriptor());
        final session = HermesRelaySession(
          repository: repository,
          relay: relay,
          identityGuard: guard,
          now: () => clock,
          transientStatusSink: store,
          reconnectDelays: const [Duration.zero],
        );
        addTearDown(
          () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
        );
        await session.start(localDeviceId: _localDeviceId);
        final values = <HermesTransientStatus?>[];
        final subscription = store
            .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
            .listen(values.add);
        addTearDown(subscription.cancel);
        relay.operations.clear();
        relay.blockNextV2Page();
        addTearDown(relay.releaseV2Page);
        await relay.sockets.first.controller.close();
        await relay.v2PageEntered!.future;
        expect(relay.sockets, hasLength(2));
        final pagesWhileBlocked = relay.richPageCalls;
        final earlySocket = relay.sockets.last;
        if (failsWithError) {
          earlySocket.closeRelease = Completer<void>();
          earlySocket.closeEntered = Completer<void>();
          addTearDown(() {
            if (!earlySocket.closeRelease!.isCompleted) {
              earlySocket.closeRelease!.complete();
            }
          });
          earlySocket.controller.addError(StateError('socket failed'));
          await earlySocket.closeEntered!.future;
        } else {
          await earlySocket.controller.close();
        }
        clock = clock.add(const Duration(seconds: 30));
        expect(relay.sockets, hasLength(2));
        expect(relay.richPageCalls, pagesWhileBlocked);
        relay.releaseV2Page();
        if (failsWithError) {
          // The final open must wait for old-socket cleanup to settle.
          await pumpEventQueue();
          expect(relay.sockets, hasLength(2));
          earlySocket.closeRelease!.complete();
        }
        await session.waitForIdle();
        expect(relay.sockets, hasLength(3));
        expect(
          relay.operations.where((op) => op == 'open-rich-live'),
          hasLength(2),
        );
        expect(relay.richPageCalls, pagesWhileBlocked);
        expect(relay.sockets.last.isClosed, isFalse);
        relay.sockets.last.controller.add(
          _transientFrame('typing', clock.add(const Duration(seconds: 6))),
        );
        await _eventually(() => values.isNotEmpty && values.last != null);
        expect(values.last!.kind, HermesTransientStatusKind.typing);
        // A page from a live wake proves the recovery admission gate is open.
        relay.sockets.last.controller.add({'type': 'event', 'event': {}});
        await _eventually(() => relay.richPageCalls == pagesWhileBlocked + 1);
        await session.waitForIdle();
        expect(relay.sockets, hasLength(3));
      },
    );
  }

  test(
    'rich reconnect still catches up when early socket open fails',
    () async {
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor());
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        reconnectDelays: const [Duration.zero],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      relay.operations.clear();
      relay.richLiveFailuresRemaining = 1;
      relay.blockNextV2Page();
      addTearDown(relay.releaseV2Page);
      await relay.sockets.first.controller.close();
      await relay.v2PageEntered!.future;
      expect(relay.sockets, hasLength(1));
      relay.releaseV2Page();
      await session.waitForIdle();

      expect(relay.sockets, hasLength(2));
      expect(
        relay.operations,
        containsAllInOrder([
          'open-rich-live',
          'page-rich-gateway-1-0',
          'open-rich-live',
        ]),
      );
    },
  );

  test('socket diagnostics measure the blind interval after done', () async {
    var clock = DateTime.utc(2026, 9, 19);
    final logs = _captureBreadcrumbs();
    final relay = _FakeRelay();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      now: () => clock,
      reconnectDelays: const [Duration(hours: 1)],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    logs.clear();
    clock = clock.add(const Duration(seconds: 3));
    await relay.sockets.single.controller.close();
    clock = clock.add(const Duration(seconds: 5));
    relay.blockNextPage();
    final recovery = session.synchronizeNow();
    await relay.pageBlockEntered!.future;
    clock = clock.add(const Duration(seconds: 2));
    relay.releaseBlockedPage();
    await recovery;
    final socketLogs = logs
        .where((log) => log.event.startsWith('api.hermes_live_socket.'))
        .toList();
    expect(socketLogs.map((log) => log.event), [
      'api.hermes_live_socket.degraded',
      'api.hermes_live_socket.ok',
    ]);
    expect(socketLogs.first.data?['operation'], 'socket_done');
    expect(socketLogs.first.data?['upMs'], '3000');
    expect(socketLogs.last.data?['blindMs'], '7000');
    expect(socketLogs.last.data?['catchUpMs'], '2000');
  });

  test('isActive is true only between start and shutdown', () async {
    final session = HermesRelaySession(
      repository: repository,
      relay: _FakeRelay(),
      identityGuard: guard,
    );
    expect(session.isActive, isFalse);
    await session.start(localDeviceId: _localDeviceId);
    expect(session.isActive, isTrue);
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    expect(session.isActive, isFalse);
  });

  test(
    'an ended live socket is detached, not reused as ready, and reconnect stays armed',
    () async {
      final timers = _ManualTimers();
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor());
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        timerFactory: timers.call,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      await session.waitForIdle();
      expect(relay.sockets, hasLength(1));

      await relay.sockets.single.controller.close();
      // The #837 reconnect is still scheduled for the ended socket.
      await _eventually(() => timers.active.length == 1);
      expect(
        timers.active.single.delay,
        greaterThanOrEqualTo(const Duration(milliseconds: 750)),
      );
      expect(
        timers.active.single.delay,
        lessThanOrEqualTo(const Duration(seconds: 1)),
      );

      // A resume sync before that timer fires must open a fresh socket
      // rather than adopt the ended one as the gateway's live transport.
      await session.synchronizeNow();
      await session.waitForIdle();
      expect(relay.sockets, hasLength(2));
      expect(relay.sockets.last.isClosed, isFalse);
    },
  );

  test(
    'transient diagnostics throttle heartbeats but report a TTL gap',
    () async {
      var clock = DateTime.utc(2026, 9, 19);
      final logs = _captureBreadcrumbs();
      final store = HermesTransientStatusStore(now: () => clock);
      addTearDown(store.dispose);
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        now: () => clock,
        transientStatusSink: store,
        reconnectDelays: const [Duration(hours: 1)],
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      var accepted = 0;
      final subscription = store.events.listen((event) {
        if (event is HermesTransientStatusActive) accepted++;
      });
      addTearDown(subscription.cancel);
      for (var i = 0; i < 10; i++) {
        if (i > 0) clock = clock.add(const Duration(seconds: 2));
        relay.sockets.single.controller.add(
          _transientFrame('typing', clock.add(const Duration(seconds: 6))),
        );
        await _eventually(() => accepted == i + 1);
      }
      final eventId = LogEvents.apiHermesLiveTransientOk.id;
      expect(logs.where((log) => log.event == eventId), hasLength(1));
      clock = clock.add(const Duration(seconds: 7));
      relay.sockets.single.controller.add(
        _transientFrame('typing', clock.add(const Duration(seconds: 6))),
      );
      await _eventually(() => accepted == 11);
      final statusLogs = logs.where((log) => log.event == eventId).toList();
      expect(statusLogs, hasLength(2));
      expect(statusLogs.last.data?['gapMs'], '7000');
      expect(statusLogs.last.data?['kind'], 'typing');
      relay.sockets.single.controller.add(_transientFrame('working', clock));
      await _eventually(() => accepted == 12);
      for (final operation in ['clear', 'clear', 'reset', 'reset']) {
        relay.sockets.single.controller.add({
          'type': 'live',
          'event': {
            'version': 1,
            'type': 'transient_status_$operation',
            if (operation == 'clear') 'channelId': 'channel-1',
          },
        });
      }
      relay.sockets.single.controller.add(_transientFrame('working', clock));
      await _eventually(() => accepted == 13);
      expect(
        logs
            .where((log) => log.event == eventId)
            .map((log) => log.data?['operation']),
        ['active', 'active', 'active', 'clear', 'reset', 'active'],
      );
      await relay.sockets.single.controller.close();
      expect(logs.last.data?['statusCount'], '13');
    },
  );

  test('rich status clears on socket close without a reconnect race', () async {
    final fixedNow = DateTime.utc(2026, 9, 7, 12);
    final store = HermesTransientStatusStore(
      now: () => fixedNow,
      // The expiry never runs: a stalled host must not clear a hint mid-test.
      timerFactory: (delay, _) => Timer(delay, () {}),
    );
    addTearDown(store.dispose);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      now: () => fixedNow,
      transientStatusSink: store,
      reconnectDelays: const [Duration(hours: 1)],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final values = <HermesTransientStatus?>[];
    final subscription = store
        .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
        .listen(values.add);
    addTearDown(subscription.cancel);
    relay.sockets.single.controller.add(
      _transientFrame('typing', fixedNow.add(const Duration(seconds: 6))),
    );
    await _eventually(() => values.isNotEmpty && values.last != null);

    await relay.sockets.single.controller.close();
    await _eventually(() => values.last == null);
    expect(relay.sockets, hasLength(1));

    expect(values.last, equals(null));
  });

  test('malformed transient frame never disturbs the live socket', () async {
    final fixedNow = DateTime.utc(2026, 9, 7, 12);
    final store = HermesTransientStatusStore(
      now: () => fixedNow,
      // The expiry never runs: a stalled host must not clear a hint mid-test.
      timerFactory: (delay, _) => Timer(delay, () {}),
    );
    addTearDown(store.dispose);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      now: () => fixedNow,
      transientStatusSink: store,
      reconnectDelays: const [Duration(hours: 1)],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final values = <HermesTransientStatus?>[];
    final subscription = store
        .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
        .listen(values.add);
    addTearDown(subscription.cancel);
    relay.sockets.single.controller.add(
      _transientFrame('typing', fixedNow.add(const Duration(seconds: 6))),
    );
    await _eventually(() => values.isNotEmpty && values.last != null);

    relay.sockets.single.controller.add({
      'type': 'live',
      'event': {
        ...(_transientFrame(
              'working',
              fixedNow.add(const Duration(seconds: 6)),
            )['event']
            as Map<String, Object?>),
        'content': 'must never be accepted',
      },
    });
    // The socket is still delivering, so a later good hint still lands.
    relay.sockets.single.controller.add(
      _transientFrame('working', fixedNow.add(const Duration(seconds: 6))),
    );
    await _eventually(
      () => values.last?.kind == HermesTransientStatusKind.working,
    );

    expect(relay.sockets, hasLength(1));
    expect(relay.sockets.single.isClosed, isFalse);
    expect(
      values.whereType<HermesTransientStatus>().map((value) => value.kind),
      [HermesTransientStatusKind.typing, HermesTransientStatusKind.working],
    );
  });

  test('malformed topology frame still closes that socket', () async {
    final fixedNow = DateTime.utc(2026, 9, 7, 12);
    final store = HermesTransientStatusStore(
      now: () => fixedNow,
      // The expiry never runs: a stalled host must not clear a hint mid-test.
      timerFactory: (delay, _) => Timer(delay, () {}),
    );
    addTearDown(store.dispose);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      now: () => fixedNow,
      transientStatusSink: store,
      reconnectDelays: const [Duration(hours: 1)],
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    final values = <HermesTransientStatus?>[];
    final subscription = store
        .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
        .listen(values.add);
    addTearDown(subscription.cancel);
    relay.sockets.single.controller.add(
      _transientFrame('typing', fixedNow.add(const Duration(seconds: 6))),
    );
    await _eventually(() => values.isNotEmpty && values.last != null);

    relay.sockets.single.controller.add({
      'type': 'live',
      'event': {
        ..._topologyChangedFrame()['event'] as Map<String, Object?>,
        'channelId': 'not-allowed',
      },
    });
    await _eventually(() => values.last == null);
    await _eventually(() => relay.sockets.single.isClosed);

    expect(relay.sockets, hasLength(1));
  });

  test(
    'stale account live frames clear status instead of publishing',
    () async {
      final fixedNow = DateTime.utc(2026, 9, 7, 12);
      final store = HermesTransientStatusStore(
        now: () => fixedNow,
        // The expiry never runs: a stalled host must not clear a hint mid-test.
        timerFactory: (delay, _) => Timer(delay, () {}),
      );
      addTearDown(store.dispose);
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        now: () => fixedNow,
        transientStatusSink: store,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final values = <HermesTransientStatus?>[];
      final subscription = store
          .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
          .listen(values.add);
      addTearDown(subscription.cancel);
      relay.sockets.single.controller.add(
        _transientFrame('typing', fixedNow.add(const Duration(seconds: 6))),
      );
      await _eventually(() => values.isNotEmpty && values.last != null);

      currentUser = 'account-two';
      relay.sockets.single.controller.add(
        _transientFrame('working', fixedNow.add(const Duration(seconds: 6))),
      );
      await _eventually(() => values.last == null);
      expect(
        values.whereType<HermesTransientStatus>().map((value) => value.kind),
        [HermesTransientStatusKind.typing],
      );
    },
  );

  test(
    'new device generation clears status before socket replacement',
    () async {
      final fixedNow = DateTime.utc(2026, 9, 7, 12);
      final store = HermesTransientStatusStore(
        now: () => fixedNow,
        // The expiry never runs: a stalled host must not clear a hint mid-test.
        timerFactory: (delay, _) => Timer(delay, () {}),
      );
      addTearDown(store.dispose);
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        now: () => fixedNow,
        transientStatusSink: store,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      final values = <HermesTransientStatus?>[];
      final subscription = store
          .watch(gatewayId: 'gateway-1', channelId: 'channel-1')
          .listen(values.add);
      addTearDown(subscription.cancel);
      relay.sockets.single.controller.add(
        _transientFrame('typing', fixedNow.add(const Duration(seconds: 6))),
      );
      await _eventually(() => values.isNotEmpty && values.last != null);

      relay.deviceGenerationByGateway['gateway-1'] =
          '33333333-3333-4333-8333-333333333333';
      await session.synchronizeNow();
      await session.waitForIdle();

      expect(values.last, equals(null));
      expect(relay.sockets, hasLength(2));
      expect(relay.sockets.first.isClosed, isTrue);
    },
  );

  test('stale account after a rich page cannot persist metadata', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..richPageResults.add(
        _richEventsPage(
          deviceGeneration: '22222222-2222-4222-8222-222222222222',
        ),
      )
      ..afterRichPage = () => currentUser = 'account-two';
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );

    await expectLater(
      session.start(localDeviceId: '11111111-1111-4111-8111-111111111111'),
      throwsA(isA<SyncOwnershipException>()),
    );
    expect(await db.select(db.messages).get(), isEmpty);
    expect(await db.select(db.hermesMessageRichStates).get(), isEmpty);
  });

  test(
    'one session answer reaches Simple transport and clears pending',
    () async {
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);
      final result = await session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'session',
      );
      expect(result.state, HermesPromptAnswerActionState.submitted);
      expect(relay.promptAnswerOptions, ['session']);
      final target = await repository.loadPromptAnswerTarget(messageId);
      expect(target.prompt.pendingAnswer, equals(null));
      expect(target.prompt.state, HermesPromptState.submitted);
      expect(target.prompt.selectedOptionId, 'session');
    },
  );

  test('timed-out answer recovers once with the exact durable ID', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..promptAnswerErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.timedOut,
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
    await session.start(localDeviceId: _localDeviceId);
    final messageId = await _seedInteractivePrompt(repository, db);

    final result = await session.answerPrompt(
      promptLocalMessageId: messageId,
      optionId: 'once',
    );
    expect(result.state, HermesPromptAnswerActionState.submitUnknown);
    await _eventually(() => relay.promptAnswerIds.length == 2);
    await session.waitForIdle();

    expect(relay.promptAnswerIds.toSet(), hasLength(1));
    expect(relay.promptAnswerOptions, ['once', 'once']);
    expect(
      (await db.select(db.hermesMessagePromptStates).getSingle())
          .pendingAnswerId,
      equals(null),
    );
  });

  test(
    'late exact answer acceptance reconciles after the action deadline',
    () async {
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false
        ..blockNextPromptAnswer();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        interactionRequestTimeout: const Duration(milliseconds: 10),
      );
      addTearDown(() async {
        relay.releasePromptAnswer();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);

      final result = await session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      expect(result.state, HermesPromptAnswerActionState.submitUnknown);
      await _eventually(() => relay.promptAnswerIds.length == 2);
      expect(relay.promptAnswerIds.toSet(), hasLength(1));

      relay.releasePromptAnswer();
      await session.waitForIdle();

      expect(
        (await db.select(db.hermesMessagePromptStates).getSingle())
            .pendingAnswerId,
        equals(null),
      );
    },
  );

  test(
    'validated answer survives one local publication failure without resending',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..promptAcceptanceFailuresRemaining = 1;
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);

      final result = await session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      await session.waitForIdle();

      expect(result.state, HermesPromptAnswerActionState.submitted);
      expect(result.answerId, relay.promptAnswerIds.single);
      expect(relay.promptAnswerIds, hasLength(1));
      expect(blockingRepository.promptAcceptanceFinishCalls, 2);
      expect(
        (await db.select(db.hermesMessagePromptStates).getSingle())
            .pendingAnswerId,
        equals(null),
      );
    },
  );

  test(
    'accepted publication remains singly owned beyond the action deadline',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..blockPromptAcceptanceCall(1);
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
        interactionRequestTimeout: const Duration(milliseconds: 10),
      );
      addTearDown(() async {
        blockingRepository.releaseBlockedPromptAcceptance();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);

      final answering = session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      await blockingRepository.promptAcceptanceEntered!.future;
      final result = await answering.timeout(const Duration(seconds: 1));

      expect(result.state, HermesPromptAnswerActionState.submitted);
      expect(relay.promptAnswerIds, hasLength(1));
      expect(blockingRepository.promptAcceptanceFinishCalls, 1);
      expect(blockingRepository.maxActivePromptAcceptanceFinishes, 1);

      var disposed = false;
      final disposal = session
          .dispose(cause: HermesSocketRetireCause.lifecycle)
          .then((_) => disposed = true);
      await pumpEventQueue();
      expect(disposed, isFalse);

      blockingRepository.releaseBlockedPromptAcceptance();
      await disposal.timeout(const Duration(seconds: 1));
      expect(
        (await db.select(db.hermesMessagePromptStates).getSingle())
            .pendingAnswerId,
        equals(null),
      );
    },
  );

  test('gateway retirement waits for actual accepted publication', () async {
    final blockingRepository = _BlockingRepository(repository)
      ..blockPromptAcceptanceCall(1);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false;
    final session = HermesRelaySession(
      repository: blockingRepository,
      relay: relay,
      identityGuard: guard,
      interactionRequestTimeout: const Duration(milliseconds: 10),
    );
    addTearDown(() async {
      blockingRepository.releaseBlockedPromptAcceptance();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: _localDeviceId);
    final messageId = await _seedInteractivePrompt(repository, db);

    final result = await session.answerPrompt(
      promptLocalMessageId: messageId,
      optionId: 'once',
    );
    expect(result.state, HermesPromptAnswerActionState.submitted);
    expect(blockingRepository.promptAcceptanceFinishCalls, 1);
    relay.gateways.clear();
    await session.synchronizeNow();
    var retired = false;
    final retirement = session.waitForIdle().then((_) => retired = true);
    await pumpEventQueue();
    expect(retired, isFalse);

    blockingRepository.releaseBlockedPromptAcceptance();
    await retirement.timeout(const Duration(seconds: 1));
    expect(relay.promptAnswerIds, hasLength(1));
  });

  test(
    'shared fenced ownership waits for publication without receiving its write',
    () async {
      final authority = HermesAccountAuthority();
      repository = DriftHermesMessengerRepository(
        db,
        accountAuthority: authority,
      );
      final blockingRepository = _BlockingRepository(repository)
        ..blockPromptAcceptanceCall(1);
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
        accountAuthority: authority,
        interactionRequestTimeout: const Duration(milliseconds: 10),
      );
      addTearDown(() async {
        blockingRepository.releaseBlockedPromptAcceptance();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);

      final result = await session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      expect(result.state, HermesPromptAnswerActionState.submitted);
      authority.observeRemoteAuthorizationRejection();
      var disposed = false;
      final disposal = session
          .dispose(cause: HermesSocketRetireCause.lifecycle)
          .then((_) => disposed = true);
      await pumpEventQueue();
      expect(disposed, isFalse);

      blockingRepository.releaseBlockedPromptAcceptance();
      await disposal.timeout(const Duration(seconds: 1));
      final prompt = await db.select(db.hermesMessagePromptStates).getSingle();
      expect(prompt.pendingAnswerId, result.answerId);
      expect(prompt.pendingState, HermesStoredPromptPendingState.sending);
      expect(blockingRepository.promptAcceptanceFinishCalls, 1);
      expect(relay.promptAnswerIds, [result.answerId]);
    },
  );

  test('failed publication owns a late successful reconciliation', () async {
    final blockingRepository = _BlockingRepository(repository)
      ..promptAcceptanceFailuresRemaining = 1
      ..blockPromptAcceptanceCall(2);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false;
    final session = HermesRelaySession(
      repository: blockingRepository,
      relay: relay,
      identityGuard: guard,
      interactionRequestTimeout: const Duration(milliseconds: 10),
    );
    addTearDown(() async {
      blockingRepository.releaseBlockedPromptAcceptance();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: _localDeviceId);
    final messageId = await _seedInteractivePrompt(repository, db);

    final answering = session.answerPrompt(
      promptLocalMessageId: messageId,
      optionId: 'once',
    );
    await blockingRepository.promptAcceptanceEntered!.future;
    final result = await answering.timeout(const Duration(seconds: 1));
    expect(result.state, HermesPromptAnswerActionState.submitted);
    expect(blockingRepository.promptAcceptanceFinishCalls, 2);
    expect(blockingRepository.maxActivePromptAcceptanceFinishes, 1);
    expect(relay.promptAnswerIds, [result.answerId]);

    var disposed = false;
    final disposal = session
        .dispose(cause: HermesSocketRetireCause.lifecycle)
        .then((_) => disposed = true);
    await pumpEventQueue();
    expect(disposed, isFalse);
    blockingRepository.releaseBlockedPromptAcceptance();
    await disposal.timeout(const Duration(seconds: 1));
    expect(
      (await db.select(db.hermesMessagePromptStates).getSingle())
          .pendingAnswerId,
      equals(null),
    );
  });

  test(
    'ordinary disposal retains the admitted acceptance reconciliation',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..promptAcceptanceFailuresRemaining = 1
        ..blockPromptAcceptanceCall(1)
        ..blockPromptAcceptanceCall(2);
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
        interactionRequestTimeout: const Duration(milliseconds: 10),
      );
      addTearDown(() async {
        blockingRepository.releaseBlockedPromptAcceptanceCall(1);
        blockingRepository.releaseBlockedPromptAcceptanceCall(2);
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);

      final answering = session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      await blockingRepository.promptAcceptanceEnteredForCall(1).future;
      final result = await answering.timeout(const Duration(seconds: 1));
      expect(result.state, HermesPromptAnswerActionState.submitted);
      expect(relay.promptAnswerIds, [result.answerId]);

      var disposed = false;
      final disposal = session
          .dispose(cause: HermesSocketRetireCause.lifecycle)
          .then((_) => disposed = true);
      await Future<void>.delayed(Duration.zero);
      expect(disposed, isFalse);
      blockingRepository.releaseBlockedPromptAcceptanceCall(1);
      await blockingRepository
          .promptAcceptanceEnteredForCall(2)
          .future
          .timeout(const Duration(milliseconds: 100));
      expect(blockingRepository.promptAcceptanceFinishCalls, 2);
      expect(disposed, isFalse);

      blockingRepository.releaseBlockedPromptAcceptanceCall(2);
      await disposal.timeout(const Duration(seconds: 1));
      expect(
        (await db.select(db.hermesMessagePromptStates).getSingle())
            .pendingAnswerId,
        equals(null),
      );
    },
  );

  for (final fence in ['authorization', 'terminal', 'partition']) {
    test('$fence fence cancels disposed acceptance reconciliation', () async {
      final authority = HermesAccountAuthority();
      repository = DriftHermesMessengerRepository(
        db,
        accountAuthority: authority,
      );
      final blockingRepository = _BlockingRepository(repository)
        ..promptAcceptanceFailuresRemaining = 1
        ..blockPromptAcceptanceCall(1)
        ..blockPromptAcceptanceCall(2);
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
        accountAuthority: authority,
        interactionRequestTimeout: const Duration(milliseconds: 10),
      );
      addTearDown(() async {
        blockingRepository.releaseBlockedPromptAcceptanceCall(1);
        blockingRepository.releaseBlockedPromptAcceptanceCall(2);
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);

      final answering = session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      await blockingRepository.promptAcceptanceEnteredForCall(1).future;
      final result = await answering.timeout(const Duration(seconds: 1));
      expect(result.state, HermesPromptAnswerActionState.submitted);

      var disposed = false;
      final disposal = session
          .dispose(cause: HermesSocketRetireCause.lifecycle)
          .then((_) => disposed = true);
      await Future<void>.delayed(Duration.zero);
      expect(disposed, isFalse);
      switch (fence) {
        case 'authorization':
          authority.observeRemoteAuthorizationRejection();
        case 'terminal':
          authority.observeTerminalAccount();
        case 'partition':
          currentUser = 'account-two';
      }
      blockingRepository.releaseBlockedPromptAcceptanceCall(1);
      await disposal.timeout(const Duration(seconds: 1));

      final prompt = await db.select(db.hermesMessagePromptStates).getSingle();
      expect(blockingRepository.promptAcceptanceFinishCalls, 1);
      expect(prompt.pendingAnswerId, result.answerId);
      expect(prompt.pendingState, HermesStoredPromptPendingState.sending);
      expect(relay.promptAnswerIds, [result.answerId]);
    });
  }

  test('two actual publication failures stay submitted and bounded', () async {
    final blockingRepository = _BlockingRepository(repository)
      ..promptAcceptanceFailuresRemaining = 2
      ..blockPromptAcceptanceCall(2);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false;
    final session = HermesRelaySession(
      repository: blockingRepository,
      relay: relay,
      identityGuard: guard,
      interactionRequestTimeout: const Duration(milliseconds: 10),
    );
    addTearDown(() async {
      blockingRepository.releaseBlockedPromptAcceptance();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: _localDeviceId);
    final messageId = await _seedInteractivePrompt(repository, db);

    final answering = session.answerPrompt(
      promptLocalMessageId: messageId,
      optionId: 'once',
    );
    await blockingRepository.promptAcceptanceEntered!.future;
    final result = await answering.timeout(const Duration(seconds: 1));
    expect(result.state, HermesPromptAnswerActionState.submitted);
    expect(relay.promptAnswerIds, [result.answerId]);

    blockingRepository.releaseBlockedPromptAcceptance();
    await session.waitForIdle().timeout(const Duration(seconds: 1));
    final prompt = await db.select(db.hermesMessagePromptStates).getSingle();
    expect(blockingRepository.promptAcceptanceFinishCalls, 2);
    expect(blockingRepository.maxActivePromptAcceptanceFinishes, 1);
    expect(prompt.pendingAnswerId, result.answerId);
    expect(prompt.pendingState, HermesStoredPromptPendingState.sending);
  });

  test(
    'response without identity survives local publication failure',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..promptAcceptanceFailuresRemaining = 1;
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false
        ..promptAnswersWithoutIdentityRemaining = 1;
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);

      final result = await session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      await session.waitForIdle();

      expect(result.state, HermesPromptAnswerActionState.submitted);
      expect(relay.promptAnswerIds, hasLength(1));
      expect(blockingRepository.promptAcceptanceFinishCalls, 2);
      expect(
        (await db.select(db.hermesMessagePromptStates).getSingle())
            .pendingAnswerId,
        equals(null),
      );
    },
  );

  test(
    'late answer publication failure reconciles without a third HTTP',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..promptAcceptanceFailuresRemaining = 1;
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false
        ..blockNextPromptAnswer();
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
        interactionRequestTimeout: const Duration(milliseconds: 10),
      );
      addTearDown(() async {
        relay.releasePromptAnswer();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);

      final result = await session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      expect(result.state, HermesPromptAnswerActionState.submitUnknown);
      await _eventually(() => relay.promptAnswerIds.length == 2);
      relay.releasePromptAnswer();
      await session.waitForIdle();

      expect(relay.promptAnswerIds, hasLength(2));
      expect(relay.promptAnswerIds.toSet(), hasLength(1));
      expect(
        blockingRepository.promptAcceptanceFinishCalls,
        greaterThanOrEqualTo(2),
      );
      expect(
        (await db.select(db.hermesMessagePromptStates).getSingle())
            .pendingAnswerId,
        equals(null),
      );
    },
  );

  test(
    'shared authorization fence suppresses accepted answer publication',
    () async {
      final authority = HermesAccountAuthority();
      repository = DriftHermesMessengerRepository(
        db,
        accountAuthority: authority,
      );
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false
        ..blockNextPromptAnswer();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        accountAuthority: authority,
      );
      addTearDown(() async {
        relay.releasePromptAnswer();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);

      final answering = session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      await relay.promptAnswerEntered!.future;
      authority.observeRemoteAuthorizationRejection();
      relay.releasePromptAnswer();

      expect((await answering).state, HermesPromptAnswerActionState.submitted);
      expect(
        (await db.select(db.hermesMessagePromptStates).getSingle())
            .pendingState,
        HermesStoredPromptPendingState.sending,
      );
    },
  );

  test('shared terminal fence suppresses late answer publication', () async {
    final authority = HermesAccountAuthority();
    repository = DriftHermesMessengerRepository(
      db,
      accountAuthority: authority,
    );
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..blockNextPromptAnswer();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      accountAuthority: authority,
      interactionRequestTimeout: const Duration(milliseconds: 10),
    );
    addTearDown(() async {
      relay.releasePromptAnswer();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: _localDeviceId);
    final messageId = await _seedInteractivePrompt(repository, db);

    final answer = await session.answerPrompt(
      promptLocalMessageId: messageId,
      optionId: 'once',
    );
    expect(answer.state, HermesPromptAnswerActionState.submitUnknown);
    await _eventually(() => relay.promptAnswerIds.length == 2);
    authority.observeTerminalAccount();
    relay.releasePromptAnswer();
    await session.waitForIdle();

    final prompt = await db.select(db.hermesMessagePromptStates).getSingle();
    expect(prompt.pendingAnswerId, answer.answerId);
    expect(prompt.pendingState, HermesStoredPromptPendingState.sending);
  });

  test('Stop transport is owned before its action deadline', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..blockNextStop();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(() async {
      relay.releaseStop();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: _localDeviceId);
    final conversation = await db.select(db.conversations).getSingle();

    final stopping = session.requestLiveStop(conversationId: conversation.id);
    await relay.stopEntered!.future;
    var disposed = false;
    final disposal = session
        .dispose(cause: HermesSocketRetireCause.lifecycle)
        .then((_) => disposed = true);
    await Future<void>.delayed(Duration.zero);
    expect(disposed, isFalse);

    relay.releaseStop();
    expect((await stopping).state, HermesLiveStopState.requested);
    await disposal;
    expect(relay.stopActionIds, hasLength(1));
  });

  test('Stop rechecks shared authority immediately before HTTP', () async {
    for (final terminal in [false, true]) {
      final authority = HermesAccountAuthority();
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        accountAuthority: authority,
        interactionIdGenerator: () {
          if (terminal) {
            authority.observeTerminalAccount();
          } else {
            authority.observeRemoteAuthorizationRejection();
          }
          return terminal
              ? '33333333-3333-4333-8333-333333333331'
              : '33333333-3333-4333-8333-333333333332';
        },
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      final conversation = await db.select(db.conversations).getSingle();

      final result = await session.requestLiveStop(
        conversationId: conversation.id,
      );

      expect(result.state, HermesLiveStopState.unavailable);
      expect(result.clientActionId, equals(null));
      expect(relay.stopActionIds, isEmpty);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    }
  });

  test('gateway retirement waits for an admitted Stop transport', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..blockNextStop();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(() async {
      relay.releaseStop();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: _localDeviceId);
    final conversation = await db.select(db.conversations).getSingle();

    final stopping = session.requestLiveStop(conversationId: conversation.id);
    await relay.stopEntered!.future;
    relay.gateways.clear();
    await session.synchronizeNow();
    var drained = false;
    final drain = session.waitForIdle().then((_) => drained = true);
    await Future<void>.delayed(Duration.zero);
    expect(drained, isFalse);

    relay.releaseStop();
    expect((await stopping).state, HermesLiveStopState.requested);
    await drain;
    expect(relay.stopActionIds, hasLength(1));
  });

  test('timed-out Stop stays owned until its transport settles', () async {
    final preloaded = _BlockingRepository(repository);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..blockNextStop();
    final session = HermesRelaySession(
      repository: preloaded,
      relay: relay,
      identityGuard: guard,
      interactionRequestTimeout: const Duration(milliseconds: 10),
    );
    addTearDown(() async {
      relay.releaseStop();
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: _localDeviceId);
    final conversation = await db.select(db.conversations).getSingle();
    // Preparation reads no storage, so the 10 ms deadline meets only the
    // blocked transport.
    preloaded.preloadedBinding = await repository.loadConversationBinding(
      conversation.id,
    );

    final result = await session.requestLiveStop(
      conversationId: conversation.id,
    );
    expect(result.state, HermesLiveStopState.unknown);
    var idle = false;
    final idleWork = session.waitForIdle().then((_) => idle = true);
    await Future<void>.delayed(Duration.zero);
    expect(idle, isFalse);

    relay.releaseStop();
    await idleWork;
    expect(relay.stopActionIds, [result.clientActionId]);
  });

  test(
    'a stalled Stop preparation read settles unavailable and never sends late',
    () async {
      final stalled = _BlockingRepository(repository);
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: stalled,
        relay: relay,
        identityGuard: guard,
        interactionRequestTimeout: const Duration(milliseconds: 10),
      );
      final release = Completer<void>();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(localDeviceId: _localDeviceId);
      final conversation = await db.select(db.conversations).getSingle();
      stalled.bindingRelease = release;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final result = await session
          .requestLiveStop(conversationId: conversation.id)
          .timeout(const Duration(seconds: 2));

      expect(result.state, HermesLiveStopState.unavailable);
      expect(result.clientActionId, equals(null));
      expect(relay.stopActionIds, isEmpty);
      final deadline = logs
          .where((line) => line.contains('operation=hermes_stop_prepare'))
          .single;
      expect(
        deadline,
        contains('event=${LogEvents.performanceBoundedOperationTimedOut.id} '),
      );

      // The read recovers after the leaf settled: the abandoned preparation
      // must not reach the transport.
      release.complete();
      await stalled.bindingReturned.future;
      await Future<void>.delayed(Duration.zero);
      await session.waitForIdle();
      expect(relay.stopActionIds, isEmpty);
    },
  );

  test(
    'terminal Stop response completes without a self-drain deadlock',
    () async {
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false
        ..stopErrors.add(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 409,
            code: HermesRelayErrorCode.accountDeleting,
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
      await session.start(localDeviceId: _localDeviceId);
      final conversation = await db.select(db.conversations).getSingle();

      final result = await session
          .requestLiveStop(conversationId: conversation.id)
          .timeout(const Duration(seconds: 1));

      expect(result.state, HermesLiveStopState.unavailable);
      await session.waitForIdle().timeout(const Duration(seconds: 1));
      expect(relay.stopActionIds, hasLength(1));
    },
  );

  test('stop terminal cleanup reports the messenger refusal reason', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final failing = _BlockingRepository(repository);
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..stopErrors.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 409,
          code: HermesRelayErrorCode.accountDeleting,
        ),
      );
    final session = HermesRelaySession(
      repository: failing,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: _localDeviceId);
    final conversation = await db.select(db.conversations).getSingle();
    failing.availabilityError = const HermesMessengerException(
      HermesMessengerFailure.gatewayDeviceMismatch,
    );
    expect(
      (await session.requestLiveStop(conversationId: conversation.id)).state,
      HermesLiveStopState.unavailable,
    );
    await session.waitForIdle();
    final terminal = logs
        .where(
          (line) =>
              line.contains('event=api.provider.failed') &&
              line.contains('operation=hermes_stop_terminal_cleanup'),
        )
        .single;
    expect(terminal, contains('errorCode=hermes_send_refused'));
    expect(terminal, contains('reason=gateway_device_mismatch'));
  });

  test(
    'unsent prepared answer is re-admitted with the same durable identity',
    () async {
      final blockingRepository = _BlockingRepository(repository)
        ..blockNextPromptPrepareAfterCommit();
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: blockingRepository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);

      final answering = session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      await blockingRepository.promptPrepareCommitted!.future;
      relay.gateways.clear();
      await session.synchronizeNow();
      blockingRepository.releaseBlockedPromptPrepare();
      final unsent = await answering;

      expect(unsent.state, HermesPromptAnswerActionState.unavailable);
      expect(relay.promptAnswerIds, isEmpty);
      final stableAnswerId = unsent.answerId;
      relay.gateways.add(
        const HermesRelayGateway(gatewayId: 'gateway-1', active: true),
      );
      await session.synchronizeNow();
      await session.waitForIdle();

      expect(relay.promptAnswerIds, [stableAnswerId]);
      expect(
        (await db.select(db.hermesMessagePromptStates).getSingle())
            .pendingAnswerId,
        equals(null),
      );
    },
  );

  test(
    'stale profile refresh and repeated wakeups use one exact replay',
    () async {
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false
        ..promptAnswerErrors.add(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 409,
            code: HermesRelayErrorCode.staleCapabilityProfile,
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
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);

      final initial = await session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      expect(initial.state, HermesPromptAnswerActionState.failed);
      await _eventually(() => relay.capabilityGetCalls >= 2);
      await session.waitForIdle();
      await Future.wait([
        session.synchronizeNow(),
        session.synchronizeNow(),
        session.synchronizeNow(),
      ]);
      await _eventually(() => relay.promptAnswerIds.length == 2);
      await session.waitForIdle();

      expect(relay.promptAnswerIds, hasLength(2));
      expect(relay.promptAnswerIds.toSet(), hasLength(1));
      expect(relay.promptAnswerOptions, ['once', 'once']);
      expect(
        (await db.select(db.hermesMessagePromptStates).getSingle())
            .pendingAnswerId,
        equals(null),
      );
    },
  );

  for (final disconnected in [false, true]) {
    test(
      'prompt pre-prepare readiness recovers manually (disconnected: $disconnected)',
      () async {
        final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
          ..capabilityPutChanged = false;
        final observedRepository = _BlockingRepository(repository);
        final session = HermesRelaySession(
          repository: observedRepository,
          relay: relay,
          identityGuard: guard,
          reconnectDelays: const [Duration.zero],
        );
        addTearDown(() async {
          relay.releaseV2Page();
          await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        });
        await session.start(localDeviceId: _localDeviceId);
        final messageId = await _seedInteractivePrompt(repository, db);
        relay.blockNextV2Page();
        if (disconnected) {
          await relay.sockets.single.controller.close();
        } else {
          relay.sockets.single.controller.add({'type': 'event'});
        }
        await relay.v2PageEntered!.future;

        final answer = await session.answerPrompt(
          promptLocalMessageId: messageId,
          optionId: 'once',
        );

        expect(answer.state.name, 'preparationNotStarted');
        expect(answer.answerId, equals(null));
        expect(observedRepository.promptPrepareCalls, 0);
        expect(relay.promptAnswerIds, isEmpty);
        expect(
          (await db.select(db.hermesMessagePromptStates).getSingle())
              .pendingAnswerId,
          equals(null),
        );
        relay.releaseV2Page();
        await session.waitForIdle();
        expect(relay.promptAnswerIds, isEmpty);
        final recovered = await session.answerPrompt(
          promptLocalMessageId: messageId,
          optionId: 'once',
        );
        expect(recovered.state, HermesPromptAnswerActionState.submitted);
        expect(observedRepository.promptPrepareCalls, 1);
        expect(relay.promptAnswerIds, hasLength(1));
      },
    );
  }

  test(
    'explicit answer Retry waits through Simple readiness recovery',
    () async {
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(() async {
        relay.releaseV2Page();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);
      final target = await repository.loadPromptAnswerTarget(messageId);
      final previous = await repository.preparePromptAnswer(
        target: target,
        optionId: 'session',
        deviceId: _localDeviceId,
        deviceGeneration: '22222222-2222-4222-8222-222222222222',
      );
      await repository.finishPromptAnswerAttempt(
        previous,
        const HermesPromptAnswerOutcome.rejected(
          HermesPromptAnswerFailureReason.knownRejection,
        ),
      );
      relay.blockNextV2Page();
      relay.sockets.single.controller.add({'type': 'event'});
      await relay.v2PageEntered!.future;

      Future<HermesPromptAnswerActionResult> retry() => withHermesShownPrompt(
        target.prompt,
        () => session.answerPrompt(
          promptLocalMessageId: messageId,
          optionId: 'session',
        ),
        retry: true,
      );
      final waiting = await retry();
      expect(
        waiting.state,
        HermesPromptAnswerActionState.preparationNotStarted,
      );
      expect(waiting.answerId, equals(null));
      expect(relay.promptAnswerIds, isEmpty);
      expect(
        (await repository.loadPromptAnswerTarget(
          messageId,
        )).prompt.pendingAnswer!.answerId,
        previous.answerId,
      );
      relay.releaseV2Page();
      await session.waitForIdle();
      expect(relay.promptAnswerIds, isEmpty);
      final sent = await retry();
      expect(sent.state, HermesPromptAnswerActionState.submitted);
      expect(relay.promptAnswerIds, [previous.answerId]);
    },
  );

  test('validated answer remains truthful after HTTP ownership loss', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false
      ..blockNextPromptAnswer();
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(() async {
      relay.releasePromptAnswer();
      currentUser = 'account-one';
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    });
    await session.start(localDeviceId: _localDeviceId);
    final messageId = await _seedInteractivePrompt(repository, db);

    final answering = session.answerPrompt(
      promptLocalMessageId: messageId,
      optionId: 'once',
    );
    await relay.promptAnswerEntered!.future;
    currentUser = 'account-two';
    relay.releasePromptAnswer();
    final answer = await answering;

    expect(answer.state, HermesPromptAnswerActionState.submitted);
    expect(answer.answerId, relay.promptAnswerIds.single);
    expect(
      (await db.select(db.hermesMessagePromptStates).getSingle()).pendingState,
      HermesStoredPromptPendingState.sending,
    );
  });

  test(
    'restored prompt without pending answer stays unavailable during recovery',
    () async {
      final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
        ..capabilityPutChanged = false;
      final observedRepository = _BlockingRepository(repository);
      final session = HermesRelaySession(
        repository: observedRepository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(() async {
        relay.releaseV2Page();
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      });
      await session.start(localDeviceId: _localDeviceId);
      final messageId = await _seedInteractivePrompt(repository, db);
      await db.customStatement(
        'UPDATE hermes_message_prompt_states SET restore_quarantined = 1',
      );
      relay.blockNextV2Page();
      relay.sockets.single.controller.add({'type': 'event'});
      await relay.v2PageEntered!.future;
      final result = await session.answerPrompt(
        promptLocalMessageId: messageId,
        optionId: 'once',
      );
      expect(result.state, HermesPromptAnswerActionState.unavailable);
      expect(observedRepository.promptPrepareCalls, 0);
      expect(relay.promptAnswerIds, isEmpty);
      expect(
        (await db.select(db.hermesMessagePromptStates).getSingle())
            .pendingAnswerId,
        equals(null),
      );
    },
  );

  test('restored prompt quarantine prevents every answer HTTP call', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: _localDeviceId);
    final messageId = await _seedInteractivePrompt(repository, db);
    await db.customStatement(
      'UPDATE hermes_message_prompt_states SET restore_quarantined = 1',
    );

    final result = await session.answerPrompt(
      promptLocalMessageId: messageId,
      optionId: 'once',
    );
    expect(result.state, HermesPromptAnswerActionState.unavailable);
    expect(relay.promptAnswerIds, isEmpty);
  });

  test('Stop requested disconnected and unknown stay RAM-only', () async {
    final relay = _VersionedFakeRelay(descriptor: _richDescriptor())
      ..capabilityPutChanged = false;
    var nextAction = 1;
    final session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: guard,
      interactionIdGenerator: () => switch (nextAction++) {
        1 => '33333333-3333-4333-8333-333333333331',
        2 => '33333333-3333-4333-8333-333333333332',
        _ => '33333333-3333-4333-8333-333333333333',
      },
    );
    addTearDown(
      () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
    );
    await session.start(localDeviceId: _localDeviceId);
    final conversation = await db.select(db.conversations).getSingle();
    final beforeMessages = await db.select(db.messages).get();
    final beforeOutbox = await db.select(db.hermesOutboxItems).get();

    final requested = await session.requestLiveStop(
      conversationId: conversation.id,
    );
    relay.stopErrors.add(
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.hermesNotConnected,
      ),
    );
    final disconnected = await session.requestLiveStop(
      conversationId: conversation.id,
    );
    relay.stopErrors.add(
      const HermesRelayTransportException(HermesRelayTransportFailure.timedOut),
    );
    final unknown = await session.requestLiveStop(
      conversationId: conversation.id,
    );

    expect(requested.state, HermesLiveStopState.requested);
    expect(disconnected.state, HermesLiveStopState.disconnected);
    expect(unknown.state, HermesLiveStopState.unknown);
    expect(relay.stopActionIds, [
      requested.clientActionId,
      disconnected.clientActionId,
      unknown.clientActionId,
    ]);
    expect(await db.select(db.messages).get(), beforeMessages);
    expect(await db.select(db.hermesOutboxItems).get(), beforeOutbox);
  });

  test(
    'ready-session facade reports no delegation without awaiting startup',
    () async {
      const interactions = HermesRelayInteractions(currentSession: _noSession);
      final answer = await interactions.answerPrompt(
        promptLocalMessageId: 1,
        optionId: 'once',
      );
      final stop = await interactions.requestLiveStop(conversationId: 1);

      expect(answer.state, HermesPromptAnswerActionState.notAttempted);
      expect(stop.state, HermesLiveStopState.unavailable);
    },
  );

  group('catch-up signal', () {
    test('is true only while a relay page pass is in flight', () async {
      final relay = _VersionedFakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      expect(repository.debugCatchingUpGateways, isEmpty);

      relay.blockNextV2Page();
      final pass = session.synchronizeNow();
      await relay.v2PageEntered!.future;
      expect(repository.debugCatchingUpGateways, {'gateway-1'});

      relay.releaseV2Page();
      await pass;
      await session.waitForIdle();
      expect(repository.debugCatchingUpGateways, isEmpty);
    });

    test('a failing page pass never leaves the signal stuck true', () async {
      final relay = _VersionedFakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      final pagesBefore = relay.v2PageCalls;

      relay.v2PageResults.add(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.networkUnavailable,
        ),
      );
      await session.synchronizeNow();
      await session.waitForIdle();

      expect(relay.v2PageCalls, greaterThan(pagesBefore));
      expect(repository.debugCatchingUpGateways, isEmpty);
    });

    test('disposing mid-pass clears the signal', () async {
      final relay = _VersionedFakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      await session.start(localDeviceId: _localDeviceId);
      relay.blockNextV2Page();
      // Disposing mid-pass makes this pass fail closed; the assertion below
      // is about the signal, not about the pass surviving the dispose.
      final pass = session.synchronizeNow().then<void>(
        (_) {},
        onError: (Object _) {},
      );
      await relay.v2PageEntered!.future;
      expect(repository.debugCatchingUpGateways, {'gateway-1'});

      final disposed = session.dispose(
        cause: HermesSocketRetireCause.lifecycle,
      );
      relay.releaseV2Page();
      await pass;
      await disposed;

      expect(repository.debugCatchingUpGateways, isEmpty);
    });

    test('an open delivery stream sees the signal change', () async {
      final relay = _VersionedFakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      final seen = <bool>[];
      final subscription = repository
          .watchConversationDelivery(channel.conversationId)
          .listen((delivery) => seen.add(delivery.catchingUp));
      addTearDown(subscription.cancel);
      await _untilTrue(() => seen.isNotEmpty);
      expect(seen.last, isFalse);

      relay.blockNextV2Page();
      final pass = session.synchronizeNow();
      await relay.v2PageEntered!.future;
      await _untilTrue(() => seen.last);

      relay.releaseV2Page();
      await pass;
      await session.waitForIdle();
      await _untilTrue(() => !seen.last);
    });
  });

  group('reconnect backoff under a sustained outage', () {
    void expectJittered(Duration actual, Duration base) {
      expect(actual, greaterThanOrEqualTo(base * 3 ~/ 4));
      expect(actual, lessThanOrEqualTo(base));
    }

    const refused = HermesRelayTransportException(
      HermesRelayTransportFailure.networkUnavailable,
    );

    Future<
      ({HermesRelaySession session, _FakeRelay relay, _ManualTimers timers})
    >
    startWithManualTimers() async {
      final timers = _ManualTimers();
      final relay = _FakeRelay();
      final session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: guard,
        timerFactory: timers.call,
      );
      addTearDown(
        () => session.dispose(cause: HermesSocketRetireCause.lifecycle),
      );
      await session.start(localDeviceId: _localDeviceId);
      return (session: session, relay: relay, timers: timers);
    }

    Future<Duration> fireAndAwaitNext(_ManualTimers timers) async {
      final timer = timers.active.single;
      timer.fire();
      await _eventually(
        () =>
            timers.active.length == 1 &&
            !identical(timers.active.single, timer),
      );
      return timers.active.single.delay;
    }

    test(
      'sustained refusal reaches and holds the cap, probing instead of re-registering',
      () async {
        final (:session, :relay, :timers) = await startWithManualTimers();
        relay
          ..registerError = refused
          ..listGatewayError = refused;
        final registrations = relay.operations
            .where((operation) => operation == 'register-device')
            .length;

        await relay.sockets.single.controller.close();
        await _eventually(() => timers.active.length == 1);
        final delays = [timers.active.single.delay];
        for (var attempt = 0; attempt < 11; attempt++) {
          delays.add(await fireAndAwaitNext(timers));
        }

        const expected = [1, 2, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4];
        for (var index = 0; index < expected.length; index++) {
          expectJittered(delays[index], Duration(seconds: expected[index]));
        }
        // One full reconnect found the outage; every later attempt was a
        // single read probe that left the paused gateway untouched.
        expect(
          relay.operations
              .where((operation) => operation == 'register-device')
              .length,
          registrations + 1,
        );
        expect(relay.sockets, hasLength(1));
        await session.waitForIdle();
      },
    );

    test(
      'topology retains bounded backoff and resume immediately reprobes',
      () async {
        final (:session, :relay, :timers) = await startWithManualTimers();
        relay
          ..registerError = refused
          ..listGatewayError = refused;
        await relay.sockets.single.controller.close();
        await _eventually(() => timers.active.length == 1);
        for (var attempt = 0; attempt < 4; attempt++) {
          await fireAndAwaitNext(timers);
        }
        expectJittered(timers.active.single.delay, const Duration(seconds: 4));

        await expectLater(
          session.synchronizeNow(),
          throwsA(isA<HermesRelayTransportException>()),
        );
        expectJittered(timers.active.single.delay, const Duration(seconds: 4));

        session.setLiveSuspended(true);
        expect(timers.active, isEmpty);
        session.setLiveSuspended(false);
        expect(timers.active.single.delay, Duration.zero);

        // The resume sync, not the reconnect timer, heals the gateway: any
        // accepted socket ends the outage and restarts the schedule.
        relay
          ..registerError = null
          ..listGatewayError = null;
        await session.synchronizeNow();
        await session.waitForIdle();
        expect(relay.sockets, hasLength(2));
        expect(timers.active, isEmpty);

        await relay.sockets.last.controller.close();
        await _eventually(() => timers.active.length == 1);
        expectJittered(timers.active.single.delay, const Duration(seconds: 1));
      },
    );

    test('a backgrounded app parks reconnects until it returns', () async {
      final (:session, :relay, :timers) = await startWithManualTimers();
      final operations = relay.operations.length;
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      relay.sockets.single.closeCode = 1001;
      session.setLiveSuspended(true);
      await relay.sockets.single.controller.close();
      await session.waitForIdle();

      expect(timers.active, isEmpty);
      expect(relay.operations, hasLength(operations));
      final close = lines.singleWhere(
        (line) => line.contains('operation=socket_done'),
      );
      expect(close, contains('event=api.hermes_live_socket.observed'));
      expect(close, contains('lifecycleState=paused'));
      expect(close, contains('detachReason=background_close'));
      expect(close, contains('socketRef='));
      expect(close, contains('closeCode=1001'));

      session.setLiveSuspended(false);
      expect(timers.active.single.delay, Duration.zero);
      expect(lines.join(), contains('operation=resume_reconnect'));
      expect(lines.join(), contains('reason=foreground_reprobe'));
      timers.active.single.fire();
      await _eventually(() => relay.sockets.length == 2);
      await session.waitForIdle();
    });

    test(
      'a foreground ended socket is a warning with its close code',
      () async {
        final (:session, :relay, :timers) = await startWithManualTimers();
        session.setLiveSuspended(false);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        relay.sockets.single.closeCode = 1006;
        await relay.sockets.single.controller.close();
        await session.waitForIdle();
        final close = lines.singleWhere(
          (line) => line.contains('operation=socket_done'),
        );
        expect(close, contains('event=api.hermes_live_socket.degraded'));
        expect(close, contains('lifecycleState=resumed'));
        expect(close, contains('detachReason=unexpected_end'));
        expect(close, contains('closeCode=1006'));
        expect(close, matches(RegExp(r'socketRef=[0-9a-f]{10}')));
        expect(close, isNot(contains('gateway-1')));
        expect(timers.active, hasLength(1));
      },
    );

    test('a 429 Retry-After floors the next reconnect', () async {
      final (:session, :relay, :timers) = await startWithManualTimers();
      relay.registerError = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 429,
        retryAfter: Duration(seconds: 45),
      );

      await relay.sockets.single.controller.close();
      await _eventually(() => timers.active.length == 1);
      expectJittered(timers.active.single.delay, const Duration(seconds: 1));

      expect(await fireAndAwaitNext(timers), const Duration(seconds: 45));
      await session.waitForIdle();
    });

    test(
      'a topology pass that fails after pausing live gateways re-arms them',
      () async {
        final (:session, :relay, :timers) = await startWithManualTimers();
        relay.registerError = refused;

        await expectLater(
          session.synchronizeNow(),
          throwsA(isA<HermesRelayTransportException>()),
        );
        await session.waitForIdle();

        expect(relay.sockets.single.isClosed, isTrue);
        expect(timers.active, hasLength(1));
        relay.registerError = null;
        final delay = timers.active.single.delay;
        expectJittered(delay, const Duration(seconds: 1));
        timers.active.single.fire();
        await _eventually(() => relay.sockets.length == 2);
        await session.waitForIdle();
      },
    );

    test(
      'a burst of push wakes reuses the ready gateway instead of N topology passes',
      () async {
        final (:session, :relay, timers: _) = await startWithManualTimers();
        final topologyReads = relay.operations
            .where((operation) => operation == 'list-gateways')
            .length;
        relay.pages.add(
          _page([_event(1, 'arrived while closed', 'hermes_to_app', 1001)]),
        );

        expect(
          await session.synchronizeGatewayThrough(
            gatewayId: 'gateway-1',
            cursor: 1,
          ),
          isTrue,
        );
        final afterFirstWake = relay.operations.length;
        for (var wake = 0; wake < 4; wake++) {
          expect(
            await session.synchronizeGatewayThrough(
              gatewayId: 'gateway-1',
              cursor: 1,
            ),
            isTrue,
          );
        }
        final concurrent = await Future.wait([
          for (var wake = 0; wake < 5; wake++)
            session.synchronizeGatewayThrough(
              gatewayId: 'gateway-1',
              cursor: 1,
            ),
        ]);

        expect(concurrent, everyElement(isTrue));
        expect(relay.operations, hasLength(afterFirstWake));
        expect(
          relay.operations
              .where((operation) => operation == 'list-gateways')
              .length,
          topologyReads,
        );
        await session.waitForIdle();
      },
    );
  });
}

Future<void> _untilTrue(bool Function() condition) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('condition did not become true');
}

HermesRelaySession? _noSession() => null;

typedef _CapturedBreadcrumb = ({
  String event,
  String? category,
  String? type,
  Map<String, Object?>? data,
});

const _privateTopologySentinel = 'PRIVATE_LINKED_TOPOLOGY_SENTINEL';

List<_CapturedBreadcrumb> _captureBreadcrumbs() {
  final breadcrumbs = <_CapturedBreadcrumb>[];
  AppLogger.instance.installBreadcrumbSink((eventName, {category, type, data}) {
    breadcrumbs.add((
      event: eventName,
      category: category,
      type: type,
      data: data,
    ));
  });
  addTearDown(AppLogger.instance.clearBreadcrumbSink);
  return breadcrumbs;
}

List<_CapturedBreadcrumb> _linkedTopologyFallbacks(
  List<_CapturedBreadcrumb> breadcrumbs,
) => breadcrumbs
    .where(
      (breadcrumb) =>
          breadcrumb.event == LogEvents.apiProviderDegraded.id &&
          breadcrumb.data?['operation'] == 'hermes_linked_topology_fallback',
    )
    .toList(growable: false);

const _localDeviceId = '11111111-1111-4111-8111-111111111111';

Future<int> _seedInteractivePrompt(
  DriftHermesMessengerRepository repository,
  AppDatabase db,
) async {
  await repository.applyRemoteEventBatch(
    gatewayId: 'gateway-1',
    nextCursor: 1,
    events: [
      HermesRemoteEvent(
        kind: HermesRemoteEventKind.message,
        channelId: 'channel-1',
        eventId: 'prompt-event',
        relayMessageId: 'prompt-message',
        sequence: 1,
        direction: HermesMessageDirection.inbound,
        text: 'Allow this action?',
        createdAt: DateTime.utc(2026, 9, 9),
        prompt: HermesPrompt(
          body: 'Allow this action?',
          promptId: 'abcdef.12345678',
          kind: HermesPromptKind.approval,
          options: const [
            HermesPromptOption(
              id: 'once',
              label: 'Allow Once',
              style: HermesPromptOptionStyle.primary,
            ),
            HermesPromptOption(id: 'session', label: 'Allow Session'),
            HermesPromptOption(
              id: 'deny',
              label: 'Deny',
              style: HermesPromptOptionStyle.danger,
            ),
          ],
          state: HermesPromptState.open,
          ownerEvidence: HermesPromptOwnerEvidence.matching,
          selectedOptionId: null,
        ),
      ),
    ],
  );
  return (await db.select(db.messages).getSingle()).id;
}

HermesRelayProtocolDescriptor _richDescriptor() =>
    HermesRelayProtocolDescriptor.fromJson({
      'protocolVersion': 2,
      'capabilities': [
        for (final capability in HermesRelayProtocolCapability.values)
          capability.wireName,
      ],
      'actions': const ['send_text', 'send_reply', 'answer_prompt', 'stop_run'],
      'eventTypes': const ['message_created', 'message_edited'],
    });

HermesRelayCapabilityProfile _capabilityProfile({
  required String deviceId,
  required String generation,
  required int revision,
  required List<HermesRelayProtocolCapability> capabilities,
}) => HermesRelayCapabilityProfile.fromJson({
  'protocolVersion': 2,
  'deviceId': deviceId,
  'deviceGeneration': generation,
  'capabilityRevision': revision,
  'capabilities': [for (final capability in capabilities) capability.wireName],
});

HermesRelayEventPageV2 _richEventsPage({required String deviceGeneration}) =>
    HermesRelayEventPageV2.fromJson(
      {
        'protocolVersion': 2,
        'kind': 'events',
        'deviceGeneration': deviceGeneration,
        'events': [
          {
            'eventId': 'rich-page-event',
            'sequence': 1,
            'createdAt': 1788244496000,
            'type': 'message_created',
            'gatewayId': 'gateway-1',
            'channelId': 'channel-1',
            'messageId': 'rich-page-message',
            'direction': 'hermes_to_app',
            'content': 'must remain remote',
            'metadata': {
              'version': 2,
              'contentKind': 'text',
              'textFormat': 'markdown',
              'reactions': [
                {'actor': 'hermes', 'emoji': '✅'},
              ],
            },
          },
        ],
        'nextCursor': 1,
      },
      expectedGatewayId: 'gateway-1',
      expectedDeviceGeneration: deviceGeneration,
      afterCursor: 0,
      limit: 50,
      effectiveCapabilities: _richDescriptor().capabilities,
    );

Map<String, Object?> _transientFrame(String status, DateTime expiresAt) => {
  'type': 'live',
  'event': {
    'version': 1,
    'type': 'transient_status',
    'channelId': 'channel-1',
    'status': status,
    'expiresAt': expiresAt.millisecondsSinceEpoch,
  },
};

Map<String, Object?> _topologyChangedFrame() => {
  'type': 'live',
  'event': {'version': 1, 'type': 'topology_changed'},
};

HermesRelayQualifiedTopology _qualifiedTopology({
  required List<
    ({
      String channelId,
      String displayName,
      bool archived,
      String? parentChannelId,
    })
  >
  channels,
  String generation = '22222222-2222-4222-8222-222222222222',
  int capabilityRevision = 5,
}) => HermesRelayQualifiedTopology.fromJson(
  {
    'protocolVersion': 2,
    'deviceGeneration': generation,
    'capabilityRevision': capabilityRevision,
    'channels': [
      for (final channel in channels)
        {
          'gatewayId': 'gateway-1',
          'channelId': channel.channelId,
          'displayName': channel.displayName,
          'archived': channel.archived,
          'home': false,
          'createdAt': 1,
          'parentChannelId': channel.parentChannelId,
        },
    ],
  },
  expectedGatewayId: 'gateway-1',
  expectedDeviceGeneration: generation,
  expectedCapabilityRevision: capabilityRevision,
);

Future<({int conversationId, int localMessageId})> _seedReplyTarget(
  DriftHermesMessengerRepository repository,
  AppDatabase db,
) async {
  final conversationId = await repository.findConversationId(
    gatewayId: 'gateway-1',
    channelId: 'channel-1',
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
        text: 'target',
        createdAt: DateTime.utc(2026, 9, 7),
      ),
    ],
  );
  final target = (await db.select(db.messages).get()).singleWhere(
    (message) => message.content == 'target',
  );
  return (conversationId: conversationId!, localMessageId: target.id);
}

Future<void> _eventually(
  bool Function() condition, {
  int attempts = 100,
}) async {
  for (var attempt = 0; attempt < attempts; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('condition did not become true');
}

HermesRelayEventPage _page(List<HermesRelayEventDto> events) =>
    HermesRelayEventPage(events: events, nextCursor: events.last.sequence);

HermesRelayEventDto _event(
  int sequence,
  String content,
  String direction,
  int createdAt, {
  String channelId = 'channel-1',
  String gatewayId = 'gateway-1',
}) => HermesRelayEventDto.fromJson({
  'eventId': 'event-$sequence',
  'sequence': sequence,
  'createdAt': createdAt,
  'type': 'message_created',
  'gatewayId': gatewayId,
  'channelId': channelId,
  'messageId': direction == 'app_to_hermes'
      ? 'client-$sequence'
      : 'relay-$sequence',
  'direction': direction,
  'content': content,
});

Future<void> _seedV2Pending(
  DriftHermesMessengerRepository repository, {
  required int throughCursor,
}) async {
  const deviceId = '11111111-1111-4111-8111-111111111111';
  const generation = '22222222-2222-4222-8222-222222222222';
  await repository.bindChannel(
    gatewayId: 'gateway-1',
    localDeviceId: deviceId,
    channelId: 'channel-1',
    displayName: 'Helper',
  );
  final stored = await repository.loadGatewayRecovery('gateway-1');
  var snapshot = await repository.adoptRecipient(
    HermesRecipientAdoption(
      gatewayId: 'gateway-1',
      registeredRecipientId: deviceId,
      registeredDeviceGeneration: generation,
      protocol: HermesRecipientProtocol.version2,
      expectedStoredEpoch: HermesStoredRecipientEpoch(
        recipientId: stored!.recipientId,
        deviceGeneration: stored.deviceGeneration,
      ),
    ),
  );
  snapshot = await repository.persistNormalRealPage(
    HermesRecoveryRealPage(
      fence: snapshot.fence,
      requestedAfterCursor: 0,
      nextCursor: throughCursor,
      events: [
        for (var sequence = 1; sequence <= throughCursor; sequence++)
          _event(
            sequence,
            'event $sequence',
            'hermes_to_app',
            1000 + sequence,
          ).toRemoteEvent(),
      ],
    ),
  );
  expect(snapshot.pendingAckCursor, throughCursor);
}

HermesRelayEventPageV2 _v2EventsPage({
  required String gatewayId,
  required String generation,
  required int afterCursor,
  required int throughCursor,
  String direction = 'hermes_to_app',
}) => HermesRelayEventPageV2.fromJson(
  {
    'protocolVersion': 2,
    'kind': 'events',
    'deviceGeneration': generation,
    'events': [
      for (
        var sequence = afterCursor + 1;
        sequence <= throughCursor;
        sequence++
      )
        {
          'eventId': 'repair-event-$sequence',
          'sequence': sequence,
          'createdAt': 1000 + sequence,
          'type': 'message_created',
          'gatewayId': gatewayId,
          'channelId': gatewayId == 'gateway-1' ? 'channel-1' : 'channel-2',
          'messageId': 'repair-message-$sequence',
          'direction': direction,
          'content': 'repair event $sequence',
          'metadata': const {
            'version': 1,
            'contentKind': 'text',
            'textFormat': 'plain',
          },
        },
    ],
    'nextCursor': throughCursor,
  },
  expectedGatewayId: gatewayId,
  expectedDeviceGeneration: generation,
  afterCursor: afterCursor,
  limit: 50,
);

final class _BlockingRepository
    implements
        HermesMessengerRepository,
        HermesRelayLifecycleRepository,
        HermesRecoveryRepository,
        HermesInteractiveMessengerRepository,
        HermesOutboxClaimRelease,
        HermesRichMessengerRepository {
  _BlockingRepository(this.delegate);

  @override
  Future<void> setBookmarkedLocally(
    int conversationId, {
    required bool bookmarked,
  }) => delegate.setBookmarkedLocally(conversationId, bookmarked: bookmarked);

  @override
  Future<void> setFolderLocally(int conversationId, {required int? folderId}) =>
      delegate.setFolderLocally(conversationId, folderId: folderId);

  @override
  HermesTranscriptWindow openTranscriptWindow(
    int conversationId,
    int pageSize,
  ) => (delegate as HermesRichMessengerRepository).openTranscriptWindow(
    conversationId,
    pageSize,
  );

  @override
  Stream<List<HermesConversationMessage>> watchRichConversationMessages(
    int conversationId, {
    int? limit,
  }) => (delegate as HermesRichMessengerRepository)
      .watchRichConversationMessages(conversationId, limit: limit);
  @override
  Future<HermesQueuedText> queueReply({
    required int conversationId,
    required int targetLocalMessageId,
    required String text,
  }) => (delegate as HermesRichMessengerRepository).queueReply(
    conversationId: conversationId,
    targetLocalMessageId: targetLocalMessageId,
    text: text,
  );

  final HermesMessengerRepository delegate;
  Completer<void>? topologyCommitted;
  Completer<void>? _topologyRelease;
  Completer<void>? applyCommitted;
  Completer<void>? _applyRelease;
  Completer<void>? claimCommitted;
  Completer<void>? _claimRelease;
  Completer<void>? repairRealPageCommitted;
  Completer<void>? _repairRealPageRelease;
  Completer<void>? finishCommitted;
  Completer<void>? _finishRelease;
  Completer<void>? promptPrepareCommitted;
  Completer<void>? _promptPrepareRelease;
  Completer<void>? bindingRelease;
  final bindingReturned = Completer<void>();
  HermesConversationBinding? preloadedBinding;
  Object? availabilityError;
  int pendingGatewayWatchCount = 0;
  int recoverInterruptedCalls = 0;
  int claimCalls = 0;
  int finishOutboxAttemptCalls = 0;
  int promptPrepareCalls = 0;
  int promptAcceptanceFailuresRemaining = 0;
  int promptAcceptanceFinishCalls = 0;
  int activePromptAcceptanceFinishes = 0;
  int maxActivePromptAcceptanceFinishes = 0;
  int? _latestBlockedPromptAcceptanceCall;
  final _promptAcceptanceEnteredByCall = <int, Completer<void>>{};
  final _promptAcceptanceReleaseByCall = <int, Completer<void>>{};

  Completer<void>? get promptAcceptanceEntered {
    final call = _latestBlockedPromptAcceptanceCall;
    return call == null ? null : _promptAcceptanceEnteredByCall[call];
  }

  @override
  Stream<List<Message>> watchConversationMessages(int conversationId) =>
      delegate.watchConversationMessages(conversationId);

  void blockNextTopologyAfterCommit() {
    topologyCommitted = Completer<void>();
    _topologyRelease = Completer<void>();
  }

  void releaseBlockedTopology() => _topologyRelease?.complete();

  void blockNextApplyAfterCommit() {
    applyCommitted = Completer<void>();
    _applyRelease = Completer<void>();
  }

  void releaseBlockedApply() => _applyRelease?.complete();

  void blockNextClaimAfterCommit() {
    claimCommitted = Completer<void>();
    _claimRelease = Completer<void>();
  }

  void releaseBlockedClaim() => _claimRelease?.complete();

  void blockNextRepairRealPageAfterCommit() {
    repairRealPageCommitted = Completer<void>();
    _repairRealPageRelease = Completer<void>();
  }

  void releaseBlockedRepairRealPage() => _repairRealPageRelease?.complete();

  void blockNextFinishAfterCommit() {
    finishCommitted = Completer<void>();
    _finishRelease = Completer<void>();
  }

  void releaseBlockedFinish() => _finishRelease?.complete();

  void blockNextPromptPrepareAfterCommit() {
    promptPrepareCommitted = Completer<void>();
    _promptPrepareRelease = Completer<void>();
  }

  void releaseBlockedPromptPrepare() => _promptPrepareRelease?.complete();

  void blockPromptAcceptanceCall(int call) {
    _latestBlockedPromptAcceptanceCall = call;
    _promptAcceptanceEnteredByCall[call] = Completer<void>();
    _promptAcceptanceReleaseByCall[call] = Completer<void>();
  }

  void releaseBlockedPromptAcceptance() {
    final call = _latestBlockedPromptAcceptanceCall;
    if (call == null) return;
    releaseBlockedPromptAcceptanceCall(call);
  }

  Completer<void> promptAcceptanceEnteredForCall(int call) =>
      _promptAcceptanceEnteredByCall[call]!;

  void releaseBlockedPromptAcceptanceCall(int call) {
    final release = _promptAcceptanceReleaseByCall[call];
    if (release != null && !release.isCompleted) release.complete();
  }

  @override
  Stream<Set<String>> watchPendingGatewayIds() {
    pendingGatewayWatchCount++;
    return delegate.watchPendingGatewayIds();
  }

  @override
  Stream<HermesConversationDelivery> watchConversationDelivery(
    int conversationId,
  ) => delegate.watchConversationDelivery(conversationId);

  @override
  Stream<Set<String>> watchAutomaticOutboxGatewayIds() {
    pendingGatewayWatchCount++;
    return delegate.watchAutomaticOutboxGatewayIds();
  }

  @override
  Future<void> deleteConversationLocally(int conversationId) =>
      delegate.deleteConversationLocally(conversationId);

  @override
  Future<void> markConversationRead(
    int conversationId, {
    required DateTime readThrough,
  }) => delegate.markConversationRead(conversationId, readThrough: readThrough);

  @override
  Future<void> renameConversationLocally(int conversationId, String title) =>
      delegate.renameConversationLocally(conversationId, title);

  @override
  Future<HermesConversationBinding> loadConversationBinding(
    int conversationId,
  ) async {
    final preloaded = preloadedBinding;
    if (preloaded != null) return preloaded;
    final release = bindingRelease;
    final binding = await delegate.loadConversationBinding(conversationId);
    if (release == null) return binding;
    await release.future;
    if (!bindingReturned.isCompleted) bindingReturned.complete();
    return binding;
  }

  @override
  Future<void> applyConfirmedChannelRename({
    required int conversationId,
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) => delegate.applyConfirmedChannelRename(
    conversationId: conversationId,
    gatewayId: gatewayId,
    channelId: channelId,
    displayName: displayName,
  );

  @override
  Future<HermesConversationBinding> bindChannel({
    required String gatewayId,
    required String localDeviceId,
    required String channelId,
    required String displayName,
  }) => delegate.bindChannel(
    gatewayId: gatewayId,
    localDeviceId: localDeviceId,
    channelId: channelId,
    displayName: displayName,
  );

  @override
  Future<HermesQueuedText> queueText({
    required int conversationId,
    required String text,
  }) => delegate.queueText(conversationId: conversationId, text: text);

  @override
  Future<HermesGatewayDeliverySnapshot?> loadGatewayDeliverySnapshot(
    String gatewayId,
  ) => delegate.loadGatewayDeliverySnapshot(gatewayId);

  @override
  Future<void> applyTopologySnapshot(HermesTopologySnapshot snapshot) async {
    await delegate.applyTopologySnapshot(snapshot);
    final committed = topologyCommitted;
    final release = _topologyRelease;
    if (committed != null && release != null) {
      committed.complete();
      await release.future;
      if (identical(topologyCommitted, committed)) topologyCommitted = null;
      if (identical(_topologyRelease, release)) _topologyRelease = null;
    }
  }

  @override
  Future<void> applyRelayAvailabilityLoss(
    HermesRelayAvailabilityLoss loss,
  ) async {
    if (availabilityError case final error?) throw error;
    await (delegate as HermesRelayLifecycleRepository)
        .applyRelayAvailabilityLoss(loss);
  }

  @override
  Future<HermesOutboxClaimBatch> claimEligibleOutboxAttempts(
    String gatewayId, {
    int maxAttempts = 4,
    Set<String> excludedChannelIds = const {},
  }) async {
    claimCalls++;
    final batch = await delegate.claimEligibleOutboxAttempts(
      gatewayId,
      maxAttempts: maxAttempts,
      excludedChannelIds: excludedChannelIds,
    );
    final committed = claimCommitted;
    final release = _claimRelease;
    if (batch.attempts.isNotEmpty && committed != null && release != null) {
      committed.complete();
      await release.future;
      if (identical(claimCommitted, committed)) claimCommitted = null;
      if (identical(_claimRelease, release)) _claimRelease = null;
    }
    return batch;
  }

  @override
  Future<bool> releaseUnsentOutboxAttempt(HermesOutboxAttemptFence fence) =>
      (delegate as HermesOutboxClaimRelease).releaseUnsentOutboxAttempt(fence);

  @override
  Future<bool> finishOutboxAttempt(
    HermesOutboxAttemptFence fence,
    HermesOutboxOutcome outcome,
  ) async {
    finishOutboxAttemptCalls++;
    final retained = await delegate.finishOutboxAttempt(fence, outcome);
    final committed = finishCommitted;
    final release = _finishRelease;
    if (committed != null && release != null) {
      committed.complete();
      await release.future;
      if (identical(finishCommitted, committed)) finishCommitted = null;
      if (identical(_finishRelease, release)) _finishRelease = null;
    }
    return retained;
  }

  @override
  Future<void> recoverInterruptedOutbox() async {
    recoverInterruptedCalls++;
    await delegate.recoverInterruptedOutbox();
  }

  @override
  Future<void> retryMessage(int localMessageId) =>
      delegate.retryMessage(localMessageId);

  @override
  Future<void> cancelMessage(int localMessageId) =>
      delegate.cancelMessage(localMessageId);

  @override
  Future<HermesQueuedText> sendMessageAgainAsNew(int localMessageId) =>
      delegate.sendMessageAgainAsNew(localMessageId);

  @override
  Future<void> markOutboxItemAccepted({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String relayMessageId,
    required String eventId,
    required int sequence,
  }) => delegate.markOutboxItemAccepted(
    gatewayId: gatewayId,
    channelId: channelId,
    clientMessageId: clientMessageId,
    relayMessageId: relayMessageId,
    eventId: eventId,
    sequence: sequence,
  );

  @override
  Future<void> applyRemoteEventBatch({
    required String gatewayId,
    required int nextCursor,
    required List<HermesRemoteEvent> events,
  }) async {
    await delegate.applyRemoteEventBatch(
      gatewayId: gatewayId,
      nextCursor: nextCursor,
      events: events,
    );
    final committed = applyCommitted;
    final release = _applyRelease;
    if (committed != null && release != null) {
      committed.complete();
      await release.future;
      if (identical(applyCommitted, committed)) applyCommitted = null;
      if (identical(_applyRelease, release)) _applyRelease = null;
    }
  }

  @override
  Future<void> advanceAcknowledgedCursor({
    required String gatewayId,
    required int cursor,
  }) =>
      delegate.advanceAcknowledgedCursor(gatewayId: gatewayId, cursor: cursor);

  HermesRecoveryRepository get _recovery =>
      delegate as HermesRecoveryRepository;

  @override
  Future<HermesGatewayRecoverySnapshot?> loadGatewayRecovery(
    String gatewayId,
  ) => _recovery.loadGatewayRecovery(gatewayId);

  @override
  Stream<HermesGatewayRecoverySnapshot?> watchGatewayRecovery(
    String gatewayId,
  ) => _recovery.watchGatewayRecovery(gatewayId);

  @override
  Future<HermesGatewayRecoverySnapshot> adoptRecipient(
    HermesRecipientAdoption adoption,
  ) => _recovery.adoptRecipient(adoption);

  @override
  Future<HermesGatewayRecoverySnapshot> persistNormalRealPage(
    HermesRecoveryRealPage page,
  ) => _recovery.persistNormalRealPage(page);

  @override
  Future<void> projectIndependentChannelEvents(
    HermesRecoveryRealPage page, {
    Set<String> blockedChannels = const {},
  }) => _recovery.projectIndependentChannelEvents(
    page,
    blockedChannels: blockedChannels,
  );

  @override
  Future<HermesGatewayRecoverySnapshot> persistNormalGap(
    HermesRecoveryGapPage page,
  ) => _recovery.persistNormalGap(page);

  @override
  Future<HermesGatewayRecoverySnapshot> persistRepairRealPage(
    HermesRecoveryRealPage page,
  ) async {
    final result = await _recovery.persistRepairRealPage(page);
    final committed = repairRealPageCommitted;
    final release = _repairRealPageRelease;
    if (committed != null && release != null) {
      committed.complete();
      await release.future;
      if (identical(repairRealPageCommitted, committed)) {
        repairRealPageCommitted = null;
      }
      if (identical(_repairRealPageRelease, release)) {
        _repairRealPageRelease = null;
      }
    }
    return result;
  }

  @override
  Future<HermesGatewayRecoverySnapshot> persistRepairGap(
    HermesRecoveryGapPage page, {
    required int? lastRealCursor,
  }) => _recovery.persistRepairGap(page, lastRealCursor: lastRealCursor);

  @override
  Future<HermesGatewayRecoverySnapshot> confirmExactAcknowledgement(
    HermesRecoveryFence fence, {
    required int acknowledgedCursor,
  }) => _recovery.confirmExactAcknowledgement(
    fence,
    acknowledgedCursor: acknowledgedCursor,
  );

  @override
  Future<HermesGatewayRecoverySnapshot> blockRecovery(
    HermesRecoveryFence fence, {
    required HermesRecoveryState state,
  }) => _recovery.blockRecovery(fence, state: state);

  @override
  Future<void> quarantineRestoredCandidate() =>
      _recovery.quarantineRestoredCandidate();

  HermesInteractiveMessengerRepository get _interactive =>
      delegate as HermesInteractiveMessengerRepository;

  @override
  Future<HermesPromptAnswerTarget> loadPromptAnswerTarget(
    int promptLocalMessageId,
  ) => _interactive.loadPromptAnswerTarget(promptLocalMessageId);

  @override
  Future<HermesPromptAnswerAttempt> preparePromptAnswer({
    required HermesPromptAnswerTarget target,
    required String optionId,
    required String deviceId,
    required String deviceGeneration,
  }) async {
    promptPrepareCalls++;
    final attempt = await _interactive.preparePromptAnswer(
      target: target,
      optionId: optionId,
      deviceId: deviceId,
      deviceGeneration: deviceGeneration,
    );
    final committed = promptPrepareCommitted;
    final release = _promptPrepareRelease;
    if (attempt.claimed && committed != null && release != null) {
      committed.complete();
      await release.future;
      if (identical(promptPrepareCommitted, committed)) {
        promptPrepareCommitted = null;
      }
      if (identical(_promptPrepareRelease, release)) {
        _promptPrepareRelease = null;
      }
    }
    return attempt;
  }

  @override
  Future<List<HermesPromptAnswerAttempt>> claimResumablePromptAnswers({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
  }) => _interactive.claimResumablePromptAnswers(
    gatewayId: gatewayId,
    deviceId: deviceId,
    deviceGeneration: deviceGeneration,
  );

  @override
  Future<bool> finishPromptAnswerAttempt(
    HermesPromptAnswerAttempt attempt,
    HermesPromptAnswerOutcome outcome,
  ) async {
    if (outcome.kind == HermesPromptAnswerOutcomeKind.accepted) {
      promptAcceptanceFinishCalls++;
      activePromptAcceptanceFinishes++;
      if (activePromptAcceptanceFinishes > maxActivePromptAcceptanceFinishes) {
        maxActivePromptAcceptanceFinishes = activePromptAcceptanceFinishes;
      }
      try {
        final entered =
            _promptAcceptanceEnteredByCall[promptAcceptanceFinishCalls];
        final release =
            _promptAcceptanceReleaseByCall[promptAcceptanceFinishCalls];
        if (entered != null && release != null) {
          entered.complete();
          await release.future;
        }
        if (promptAcceptanceFailuresRemaining > 0) {
          promptAcceptanceFailuresRemaining--;
          throw StateError('controlled prompt publication failure');
        }
        return await _interactive.finishPromptAnswerAttempt(attempt, outcome);
      } finally {
        activePromptAcceptanceFinishes--;
      }
    }
    return await _interactive.finishPromptAnswerAttempt(attempt, outcome);
  }

  @override
  Future<void> recoverInterruptedPromptAnswers() =>
      _interactive.recoverInterruptedPromptAnswers();
}

final class _MissingRecoveryRepository implements HermesMessengerRepository {
  @override
  Future<void> recoverInterruptedOutbox() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not needed before v2 fails closed');
}

class _FakeRelay implements HermesRelayTransport {
  final operations = <String>[];
  final gateways = <HermesRelayGateway>[
    const HermesRelayGateway(gatewayId: 'gateway-1', active: true),
  ];
  final channelsByGateway = <String, List<HermesRelayChannel>>{
    'gateway-1': [
      const HermesRelayChannel(
        gatewayId: 'gateway-1',
        channelId: 'channel-1',
        displayName: 'Helper',
        archived: false,
      ),
    ],
  };
  final deviceCreatedAtByGateway = <String, int>{'gateway-1': 1};
  final pages = <HermesRelayEventPage>[];
  final submittedIds = <String>[];
  final submittedChannelIds = <String>[];
  final putTokens = <HermesPushToken>[];
  final putRequests = <({String gatewayId, HermesPushToken token})>[];
  final serverPushTokens = <String, HermesPushToken>{};
  final registeredCreatedAtByGateway = <String, int>{};
  final openedGatewayIds = <String>[];
  final pagedGatewayIds = <String>[];
  final cursorAtRemoteAck = <(int, int)>[];
  final sockets = <_SessionSocket>[];
  int deletePushCalls = 0;
  int putPushFailuresRemaining = 0;
  int deletePushFailuresRemaining = 0;
  int submitFailuresRemaining = 0;

  /// Thrown once by the next submit to get past any held entry.
  Object? nextSubmitFailure;
  int ackFailuresRemaining = 0;
  int pageCalls = 0;
  int pageFailuresRemaining = 0;
  HermesRelayTransportException? pageError;
  HermesRelayTransportException? pageErrorAfterBlock;
  HermesRelayTransportException? ackError;
  HermesRelayTransportException? ackErrorAfterBlock;
  HermesRelayTransportException? listGatewayError;
  HermesRelayTransportException? listGatewayErrorAfterBlock;
  HermesRelayTransportException? listChannelError;
  HermesRelayTransportException? registerError;
  String? registerErrorGatewayId;
  HermesRelayTransportException? openError;
  HermesRelayTransportException? openErrorAfterBlock;
  HermesRelayTransportException? putPushError;
  bool enqueueSubmitEcho = true;
  HermesRelayTransportException? submitError;
  String? channelListFailureGatewayId;
  int blockedSubmitCount = 0;
  bool _blockEverySubmit = false;
  Completer<void>? _allSubmitRelease;
  Completer<void>? pageBlockEntered;
  Completer<void>? _pageBlockRelease;
  bool _pageBlockClaimed = false;
  Completer<void>? putBlockEntered;
  Completer<void>? _putBlockRelease;
  bool _putBlockClaimed = false;
  Completer<void>? channelListBlockEntered;
  Completer<void>? _channelListBlockRelease;
  bool _channelListBlockClaimed = false;
  Completer<void>? gatewayListBlockEntered;
  Completer<void>? _gatewayListBlockRelease;
  bool _gatewayListBlockClaimed = false;
  Completer<void>? openBlockEntered;
  Completer<void>? _openBlockRelease;
  bool _openBlockClaimed = false;
  Completer<void>? gatewayListTerminalReturned;
  Completer<void>? channelListTerminalReturned;
  String? _blockedSubmitChannelId;
  Completer<void>? submitBlockEntered;
  Completer<void>? _submitBlockRelease;
  Future<void> Function(int cursor)? onAcknowledge;
  void Function()? afterPage;
  void Function()? afterOpen;

  void blockNextPage() {
    pageBlockEntered = Completer<void>();
    _pageBlockRelease = Completer<void>();
    _pageBlockClaimed = false;
  }

  void blockNextGatewayList() {
    gatewayListBlockEntered = Completer<void>();
    _gatewayListBlockRelease = Completer<void>();
    _gatewayListBlockClaimed = false;
  }

  void releaseBlockedGatewayList() {
    _gatewayListBlockRelease?.complete();
  }

  void blockNextOpen() {
    openBlockEntered = Completer<void>();
    _openBlockRelease = Completer<void>();
    _openBlockClaimed = false;
  }

  void releaseBlockedOpen() {
    _openBlockRelease?.complete();
  }

  void markNextGatewayListTerminalReturn() {
    gatewayListTerminalReturned = Completer<void>();
  }

  void markNextChannelListTerminalReturn() {
    channelListTerminalReturned = Completer<void>();
  }

  void releaseBlockedPage() {
    _pageBlockRelease?.complete();
  }

  void blockNextPut() {
    putBlockEntered = Completer<void>();
    _putBlockRelease = Completer<void>();
    _putBlockClaimed = false;
  }

  void blockNextChannelList() {
    channelListBlockEntered = Completer<void>();
    _channelListBlockRelease = Completer<void>();
    _channelListBlockClaimed = false;
  }

  void releaseBlockedChannelList() {
    _channelListBlockRelease?.complete();
  }

  void releaseBlockedPut() {
    _putBlockRelease?.complete();
  }

  void blockSubmitForChannel(String channelId) {
    _blockedSubmitChannelId = channelId;
    submitBlockEntered = Completer<void>();
    _submitBlockRelease = Completer<void>();
  }

  void releaseBlockedSubmit() {
    _submitBlockRelease?.complete();
  }

  void blockAllSubmits() {
    _blockEverySubmit = true;
    blockedSubmitCount = 0;
    _allSubmitRelease = Completer<void>();
  }

  void releaseAllBlockedSubmits() {
    _blockEverySubmit = false;
    _allSubmitRelease?.complete();
  }

  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async {
    operations.add('list-gateways');
    final configuredError = listGatewayError;
    if (configuredError != null) {
      gatewayListTerminalReturned?.complete();
      throw configuredError;
    }
    final entered = gatewayListBlockEntered;
    final release = _gatewayListBlockRelease;
    if (entered != null && release != null && !_gatewayListBlockClaimed) {
      _gatewayListBlockClaimed = true;
      entered.complete();
      await release.future;
      gatewayListBlockEntered = null;
      _gatewayListBlockRelease = null;
    }
    final configuredErrorAfterBlock = listGatewayErrorAfterBlock;
    if (configuredErrorAfterBlock != null) {
      listGatewayErrorAfterBlock = null;
      throw configuredErrorAfterBlock;
    }
    return List.unmodifiable(gateways);
  }

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async {
    operations.add('list-channels');
    final configuredError = listChannelError;
    if (configuredError != null) {
      channelListTerminalReturned?.complete();
      throw configuredError;
    }
    if (gatewayId == channelListFailureGatewayId) {
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      );
    }
    final result = List<HermesRelayChannel>.unmodifiable(
      channelsByGateway[gatewayId] ?? const [],
    );
    final entered = channelListBlockEntered;
    final release = _channelListBlockRelease;
    if (entered != null && release != null && !_channelListBlockClaimed) {
      _channelListBlockClaimed = true;
      entered.complete();
      await release.future;
      channelListBlockEntered = null;
      _channelListBlockRelease = null;
    }
    return result;
  }

  @override
  Future<HermesRelayDevice> registerDevice(
    String gatewayId,
    String deviceId,
  ) async {
    operations.add('register-device');
    final configuredError = registerError;
    if (configuredError != null &&
        (registerErrorGatewayId == null ||
            registerErrorGatewayId == gatewayId)) {
      throw configuredError;
    }
    final createdAt = deviceCreatedAtByGateway[gatewayId] ?? 1;
    final priorCreatedAt = registeredCreatedAtByGateway[gatewayId];
    if (priorCreatedAt != null && priorCreatedAt != createdAt) {
      serverPushTokens.remove(gatewayId);
    }
    registeredCreatedAtByGateway[gatewayId] = createdAt;
    return HermesRelayDevice(deviceId: deviceId, createdAt: createdAt);
  }

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) async {
    operations.add('open-live');
    final configuredError = openError;
    if (configuredError != null) throw configuredError;
    final entered = openBlockEntered;
    final release = _openBlockRelease;
    if (entered != null && release != null && !_openBlockClaimed) {
      _openBlockClaimed = true;
      entered.complete();
      await release.future;
      openBlockEntered = null;
      _openBlockRelease = null;
    }
    final configuredErrorAfterBlock = openErrorAfterBlock;
    if (configuredErrorAfterBlock != null) {
      openErrorAfterBlock = null;
      throw configuredErrorAfterBlock;
    }
    openedGatewayIds.add(gatewayId);
    final socket = _SessionSocket();
    sockets.add(socket);
    afterOpen?.call();
    return socket;
  }

  @override
  Future<HermesRelayEventPage> pageEvents({
    required String gatewayId,
    required String deviceId,
    required int afterCursor,
    int limit = 50,
  }) async {
    operations.add('page-$afterCursor');
    pagedGatewayIds.add(gatewayId);
    pageCalls++;
    if (pageFailuresRemaining > 0) {
      pageFailuresRemaining--;
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      );
    }
    final configuredPageError = pageError;
    if (configuredPageError != null) throw configuredPageError;
    final entered = pageBlockEntered;
    final release = _pageBlockRelease;
    if (entered != null && release != null && !_pageBlockClaimed) {
      _pageBlockClaimed = true;
      entered.complete();
      await release.future;
      pageBlockEntered = null;
      _pageBlockRelease = null;
    }
    final configuredErrorAfterBlock = pageErrorAfterBlock;
    if (configuredErrorAfterBlock != null) {
      pageErrorAfterBlock = null;
      throw configuredErrorAfterBlock;
    }
    final page = pages.isEmpty
        ? HermesRelayEventPage(events: const [], nextCursor: afterCursor)
        : pages.removeAt(0);
    afterPage?.call();
    return page;
  }

  @override
  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  }) async {
    operations.add('ack-$throughCursor');
    final configuredError = ackError;
    if (configuredError != null) throw configuredError;
    if (ackFailuresRemaining > 0) {
      ackFailuresRemaining--;
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      );
    }
    await onAcknowledge?.call(throughCursor);
    final configuredErrorAfterBlock = ackErrorAfterBlock;
    if (configuredErrorAfterBlock != null) {
      ackErrorAfterBlock = null;
      throw configuredErrorAfterBlock;
    }
  }

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) async {
    submittedIds.add(clientMessageId);
    submittedChannelIds.add(channelId);
    // Assigned on entry, so concurrent held submits get distinct sequences.
    final sequence = 10 + submittedIds.length;
    if (_blockEverySubmit) {
      blockedSubmitCount++;
      await _allSubmitRelease?.future;
    }
    if (channelId == _blockedSubmitChannelId) {
      // One-shot: a later independent submit in the channel is not held.
      _blockedSubmitChannelId = null;
      submitBlockEntered?.complete();
      await _submitBlockRelease?.future;
      submitBlockEntered = null;
      _submitBlockRelease = null;
    }
    if (submitFailuresRemaining > 0) {
      submitFailuresRemaining--;
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      );
    }
    final oneShotFailure = nextSubmitFailure;
    if (oneShotFailure != null) {
      nextSubmitFailure = null;
      throw oneShotFailure;
    }
    final configuredError = submitError;
    if (configuredError != null) throw configuredError;
    if (enqueueSubmitEcho) {
      pages.add(
        _page([
          HermesRelayEventDto.fromJson({
            'eventId': 'event-$sequence',
            'sequence': sequence,
            'createdAt': 1788244496000,
            'type': 'message_created',
            'gatewayId': gatewayId,
            'channelId': channelId,
            'messageId': clientMessageId,
            'direction': 'app_to_hermes',
            'content': text,
          }),
        ]),
      );
    }
    return HermesRelaySubmission(
      gatewayId: gatewayId,
      channelId: channelId,
      messageId: clientMessageId,
      bufferId: 'buffer-$sequence',
      eventId: 'event-$sequence',
      sequence: sequence,
    );
  }

  @override
  Future<void> putPushToken({
    required String gatewayId,
    required String deviceId,
    required HermesPushToken token,
  }) async {
    putTokens.add(token);
    putRequests.add((gatewayId: gatewayId, token: token));
    serverPushTokens[gatewayId] = token;
    final entered = putBlockEntered;
    final release = _putBlockRelease;
    if (entered != null && release != null && !_putBlockClaimed) {
      _putBlockClaimed = true;
      entered.complete();
      await release.future;
      putBlockEntered = null;
      _putBlockRelease = null;
    }
    if (putPushFailuresRemaining > 0) {
      putPushFailuresRemaining--;
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      );
    }
    final configuredError = putPushError;
    if (configuredError != null) throw configuredError;
  }

  @override
  Future<void> deletePushToken({
    required String gatewayId,
    required String deviceId,
  }) async {
    deletePushCalls++;
    serverPushTokens.remove(gatewayId);
    if (deletePushFailuresRemaining > 0) {
      deletePushFailuresRemaining--;
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      );
    }
  }
}

final class _MixedTerminalAuthRelay extends _FakeRelay {
  _MixedTerminalAuthRelay() {
    enqueueSubmitEcho = false;
    channelsByGateway['gateway-1'] = const [
      HermesRelayChannel(
        gatewayId: 'gateway-1',
        channelId: 'channel-success',
        displayName: 'Successful helper',
        archived: false,
      ),
      HermesRelayChannel(
        gatewayId: 'gateway-1',
        channelId: 'channel-terminal',
        displayName: 'Terminal helper',
        archived: false,
      ),
      HermesRelayChannel(
        gatewayId: 'gateway-1',
        channelId: 'channel-auth',
        displayName: 'Authorization helper',
        archived: false,
      ),
    ];
  }

  final successStarted = Completer<void>();
  final terminalStarted = Completer<void>();
  final authorizationStarted = Completer<void>();
  final _successRelease = Completer<void>();
  final _terminalRelease = Completer<void>();
  final _authorizationRelease = Completer<void>();

  void releaseSuccess() {
    if (!_successRelease.isCompleted) _successRelease.complete();
  }

  void releaseTerminal() {
    if (!_terminalRelease.isCompleted) _terminalRelease.complete();
  }

  void releaseAuthorization() {
    if (!_authorizationRelease.isCompleted) {
      _authorizationRelease.complete();
    }
  }

  void releaseAll() {
    releaseSuccess();
    releaseTerminal();
    releaseAuthorization();
  }

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) async {
    submittedIds.add(clientMessageId);
    submittedChannelIds.add(channelId);
    switch (channelId) {
      case 'channel-success':
        if (!successStarted.isCompleted) successStarted.complete();
        await _successRelease.future;
        return HermesRelaySubmission(
          gatewayId: gatewayId,
          channelId: channelId,
          messageId: clientMessageId,
          bufferId: 'success-buffer',
          eventId: 'success-event',
          sequence: 11,
        );
      case 'channel-terminal':
        if (!terminalStarted.isCompleted) terminalStarted.complete();
        await _terminalRelease.future;
        throw const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 409,
          code: HermesRelayErrorCode.accountDeleting,
        );
      case 'channel-auth':
        if (!authorizationStarted.isCompleted) {
          authorizationStarted.complete();
        }
        await _authorizationRelease.future;
        throw const HermesRelayTransportException(
          HermesRelayTransportFailure.remoteRejected,
          statusCode: 403,
        );
      default:
        throw StateError('unexpected mixed-response channel');
    }
  }
}

final class _VersionedFakeRelay extends _FakeRelay
    implements HermesRelayVersionedTransport, HermesRelayRichTransport {
  _VersionedFakeRelay({HermesRelayProtocolDescriptor? descriptor})
    : descriptor =
          descriptor ??
          HermesRelayProtocolDescriptor.fromJson({
            'protocolVersion': 2,
            'capabilities': const [
              'typed_text_actions',
              'typed_text_events',
              'history_gaps',
            ],
            'actions': const ['send_text'],
            'eventTypes': const ['message_created', 'message_edited'],
          });

  final HermesRelayProtocolDescriptor descriptor;
  int discoveryCalls = 0;
  int v2RegistrationCalls = 0;
  int v2SubmitCalls = 0;
  int v2PageCalls = 0;
  int capabilityGetCalls = 0;
  int capabilityPutCalls = 0;
  int qualifiedChannelCalls = 0;
  int richPageCalls = 0;
  void Function()? onV2Submit;
  void Function()? onV2Ack;
  int richLiveFailuresRemaining = 0;
  bool syncSocketFrames = false;
  int richReplyCalls = 0;
  Object? discoveryError;
  void Function()? onDiscover;
  String? registeredDeviceId;
  final deviceGenerationByGateway = <String, String>{
    'gateway-1': '22222222-2222-4222-8222-222222222222',
  };
  final v2PageResults = <Object>[];
  final v2AckErrors = <Object>[];
  final v2AcknowledgedCursors = <int>[];
  final v2SubmittedGatewayIds = <String>[];
  final v2SubmittedClientMessageIds = <String>[];
  Object? v2SubmitError;
  bool capabilityPutChanged = true;
  final capabilityProfiles = <HermesRelayCapabilityProfile>[];
  final capabilityGetErrors = <Object>[];
  final capabilityPutErrors = <Object>[];
  final qualifiedChannelResults = <Object>[];
  final qualifiedDeviceIds = <String>[];
  final qualifiedDeviceGenerations = <String>[];
  final qualifiedCapabilityRevisions = <int>[];
  void Function()? afterQualifiedChannels;
  final richPageResults = <Object>[];
  final richReplyErrors = <Object>[];
  void Function()? afterRichPage;
  final richReplyTargets = <String>[];
  final richReplyTexts = <String>[];
  final richReplyClientMessageIds = <String>[];
  final richReplyDeviceGenerations = <String>[];
  final richReplyCapabilityRevisions = <int>[];
  final promptAnswerIds = <String>[];
  final promptAnswerOptions = <String>[];
  final promptAnswerErrors = <Object>[];
  final stopActionIds = <String>[];
  final stopErrors = <Object>[];
  int promptAnswersWithoutIdentityRemaining = 0;
  Completer<void>? v2RegistrationEntered;
  Completer<void>? _v2RegistrationRelease;
  Completer<void>? v2PageEntered;
  Completer<void>? _v2PageRelease;
  Completer<void>? v2AcknowledgementEntered;
  Completer<void>? _v2AcknowledgementRelease;
  Completer<void>? v2SubmitEntered;
  Completer<void>? _v2SubmitRelease;
  Completer<void>? richReplyEntered;
  Completer<void>? _richReplyRelease;
  Completer<void>? promptAnswerEntered;
  Completer<void>? _promptAnswerRelease;
  Completer<void>? stopEntered;
  Completer<void>? _stopRelease;

  void blockNextV2Registration() {
    v2RegistrationEntered = Completer<void>();
    _v2RegistrationRelease = Completer<void>();
  }

  void releaseV2Registration() => _v2RegistrationRelease?.complete();

  void blockNextV2Page() {
    v2PageEntered = Completer<void>();
    _v2PageRelease = Completer<void>();
  }

  void releaseV2Page() => _v2PageRelease?.complete();

  void blockNextV2Acknowledgement() {
    v2AcknowledgementEntered = Completer<void>();
    _v2AcknowledgementRelease = Completer<void>();
  }

  void releaseV2Acknowledgement() => _v2AcknowledgementRelease?.complete();

  void blockNextV2Submit() {
    v2SubmitEntered = Completer<void>();
    _v2SubmitRelease = Completer<void>();
  }

  void releaseV2Submit() => _v2SubmitRelease?.complete();

  void blockNextRichReply() {
    richReplyEntered = Completer<void>();
    _richReplyRelease = Completer<void>();
  }

  void releaseRichReply() => _richReplyRelease?.complete();

  void blockNextPromptAnswer() {
    promptAnswerEntered = Completer<void>();
    _promptAnswerRelease = Completer<void>();
  }

  void releasePromptAnswer() => _promptAnswerRelease?.complete();

  void blockNextStop() {
    stopEntered = Completer<void>();
    _stopRelease = Completer<void>();
  }

  void releaseStop() => _stopRelease?.complete();

  @override
  Future<HermesRelayProtocolDescriptor> discoverProtocol({
    int maximumVersion = 2,
    Set<HermesRelayProtocolCapability> acceptedCapabilities =
        hermesRelaySupportedCapabilities,
  }) async {
    discoveryCalls++;
    operations.add('discover-v$maximumVersion');
    onDiscover?.call();
    final error = discoveryError;
    if (error != null) throw error;
    return descriptor;
  }

  @override
  Future<HermesRelayVersionedDevice> registerDeviceV2(
    String gatewayId,
    String deviceId, {
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    v2RegistrationCalls++;
    operations.add('register-device-v2');
    final release = _v2RegistrationRelease;
    if (release != null) {
      v2RegistrationEntered?.complete();
      await release.future;
      _v2RegistrationRelease = null;
    }
    return HermesRelayVersionedDevice.fromJson({
      'protocolVersion': 2,
      'deviceId': registeredDeviceId ?? deviceId,
      'createdAt': deviceCreatedAtByGateway[gatewayId] ?? 1,
      'deviceGeneration':
          deviceGenerationByGateway[gatewayId] ??
          '22222222-2222-4222-8222-222222222222',
    });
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
    v2SubmitCalls++;
    operations.add('submit-v2');
    onV2Submit?.call();
    v2SubmittedGatewayIds.add(gatewayId);
    v2SubmittedClientMessageIds.add(action.clientMessageId);
    final release = _v2SubmitRelease;
    if (release != null) {
      v2SubmitEntered?.complete();
      await release.future;
      _v2SubmitRelease = null;
    }
    final submitError = v2SubmitError;
    if (submitError != null) throw submitError;
    return HermesRelayMessageAccepted.fromJson({
      'protocolVersion': 2,
      'type': 'message_accepted',
      'gatewayId': gatewayId,
      'channelId': action.channelId,
      'messageId': action.clientMessageId,
      'bufferId': 'buffer-v2',
      'eventId': 'event-v2',
      'sequence': 1,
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
    v2PageCalls++;
    operations.add('page-v2-$gatewayId-$afterCursor');
    final release = _v2PageRelease;
    if (release != null) {
      v2PageEntered?.complete();
      await release.future;
      _v2PageRelease = null;
    }
    if (v2PageResults.isNotEmpty) {
      final result = v2PageResults.removeAt(0);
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
    operations.add('ack-v2-$gatewayId-$throughCursor');
    onV2Ack?.call();
    v2AcknowledgedCursors.add(throughCursor);
    final release = _v2AcknowledgementRelease;
    if (release != null) {
      v2AcknowledgementEntered?.complete();
      await release.future;
      _v2AcknowledgementRelease = null;
    }
    if (v2AckErrors.isNotEmpty) throw v2AckErrors.removeAt(0);
    return HermesRelayAcknowledgementV2.fromJson(
      {
        'protocolVersion': 2,
        'deviceGeneration': deviceGeneration,
        'throughCursor': throughCursor,
      },
      expectedDeviceGeneration: deviceGeneration,
      expectedThroughCursor: throughCursor,
    );
  }

  @override
  Future<HermesRelayQualifiedTopology> listQualifiedChannels({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    qualifiedChannelCalls++;
    operations.add('list-qualified-channels');
    qualifiedDeviceIds.add(deviceId);
    qualifiedDeviceGenerations.add(deviceGeneration);
    qualifiedCapabilityRevisions.add(capabilityRevision);
    if (qualifiedChannelResults.isNotEmpty) {
      final result = qualifiedChannelResults.removeAt(0);
      if (result is HermesRelayQualifiedTopology) return result;
      throw result;
    }
    final result = HermesRelayQualifiedTopology.fromJson(
      {
        'protocolVersion': 2,
        'deviceGeneration': deviceGeneration,
        'capabilityRevision': capabilityRevision,
        'channels': [
          for (final channel in channelsByGateway[gatewayId] ?? const [])
            {
              'gatewayId': channel.gatewayId,
              'channelId': channel.channelId,
              'displayName': channel.displayName,
              'archived': channel.archived,
              'home': false,
              'createdAt': 1,
              'parentChannelId': null,
            },
        ],
      },
      expectedGatewayId: gatewayId,
      expectedDeviceGeneration: deviceGeneration,
      expectedCapabilityRevision: capabilityRevision,
    );
    afterQualifiedChannels?.call();
    return result;
  }

  @override
  Future<HermesRelayCapabilityProfile> getCapabilityProfile({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    capabilityGetCalls++;
    operations.add('profile-get');
    if (capabilityGetErrors.isNotEmpty) throw capabilityGetErrors.removeAt(0);
    if (capabilityProfiles.isNotEmpty) return capabilityProfiles.removeAt(0);
    return _capabilityProfile(
      deviceId: deviceId,
      generation: deviceGeneration,
      revision: 4,
      capabilities: hermesDesiredOptionalCapabilities(protocol),
    );
  }

  @override
  Future<HermesRelayCapabilityProfileUpdate> putCapabilityProfile({
    required String gatewayId,
    required HermesRelayCapabilityProfileMutation mutation,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    capabilityPutCalls++;
    operations.add('profile-put-${mutation.expectedRevision}');
    if (capabilityPutErrors.isNotEmpty) throw capabilityPutErrors.removeAt(0);
    return HermesRelayCapabilityProfileUpdate.fromJson({
      'protocolVersion': 2,
      'deviceId': mutation.deviceId,
      'deviceGeneration': mutation.deviceGeneration,
      'capabilityRevision':
          mutation.expectedRevision + (capabilityPutChanged ? 1 : 0),
      'capabilities': [
        for (final capability in mutation.capabilities) capability.wireName,
      ],
      'changed': capabilityPutChanged,
    });
  }

  @override
  Future<HermesRelayMessageAccepted> submitReply({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelaySendReplyAction action,
  }) async {
    richReplyCalls++;
    richReplyTargets.add(action.replyToMessageId);
    richReplyTexts.add(action.text);
    richReplyClientMessageIds.add(action.clientMessageId);
    richReplyDeviceGenerations.add(deviceGeneration);
    richReplyCapabilityRevisions.add(capabilityRevision);
    final release = _richReplyRelease;
    if (release != null) {
      richReplyEntered?.complete();
      await release.future;
      _richReplyRelease = null;
    }
    if (richReplyErrors.isNotEmpty) throw richReplyErrors.removeAt(0);
    return HermesRelayMessageAccepted.fromJson({
      'protocolVersion': 2,
      'type': 'message_accepted',
      'gatewayId': gatewayId,
      'channelId': action.channelId,
      'messageId': action.clientMessageId,
      'bufferId': 'rich-buffer',
      'eventId': 'rich-event',
      'sequence': 1,
    });
  }

  @override
  Future<HermesRelayPromptAnswerAccepted> answerPrompt({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelayAnswerPromptAction action,
  }) async {
    promptAnswerIds.add(action.answerId);
    promptAnswerOptions.add(action.optionId);
    final release = _promptAnswerRelease;
    if (release != null) {
      if (!(promptAnswerEntered?.isCompleted ?? true)) {
        promptAnswerEntered!.complete();
      }
      await release.future;
      _promptAnswerRelease = null;
    }
    if (promptAnswerErrors.isNotEmpty) throw promptAnswerErrors.removeAt(0);
    final result = HermesRelayPromptAnswerAccepted.fromJson({
      'protocolVersion': 2,
      'type': 'prompt_answer_accepted',
      'gatewayId': gatewayId,
      'channelId': action.channelId,
      'promptMessageId': action.promptMessageId,
      'promptId': action.promptId,
      'answerId': action.answerId,
      'optionId': action.optionId,
      'state': 'submitted',
      'bufferId': 'prompt-buffer',
      'eventId': 'prompt-answer-event',
      'sequence': 2,
    });
    if (promptAnswersWithoutIdentityRemaining > 0) {
      promptAnswersWithoutIdentityRemaining--;
      throw HermesRelayRichResponseWithoutIdentity(result);
    }
    return result;
  }

  @override
  Future<HermesRelayStopRequested> requestLiveStop({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
    required HermesRelayStopRunAction action,
  }) async {
    stopActionIds.add(action.clientActionId);
    final release = _stopRelease;
    if (release != null) {
      if (!(stopEntered?.isCompleted ?? true)) stopEntered!.complete();
      await release.future;
      _stopRelease = null;
    }
    if (stopErrors.isNotEmpty) throw stopErrors.removeAt(0);
    return HermesRelayStopRequested.fromJson({
      'protocolVersion': 2,
      'type': 'stop_requested',
      'gatewayId': gatewayId,
      'channelId': action.channelId,
      'clientActionId': action.clientActionId,
      'state': 'requested',
    });
  }

  @override
  Future<HermesRelayEventPageV2> pageRichEventsV2({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required Set<HermesRelayProtocolCapability> effectiveCapabilities,
    required int afterCursor,
    int limit = 50,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    richPageCalls++;
    operations.add('page-rich-$gatewayId-$afterCursor');
    final release = _v2PageRelease;
    if (release != null) {
      v2PageEntered?.complete();
      await release.future;
      _v2PageRelease = null;
    }
    late final HermesRelayEventPageV2 result;
    if (richPageResults.isNotEmpty) {
      final next = richPageResults.removeAt(0);
      if (next is! HermesRelayEventPageV2) throw next;
      result = next;
    } else {
      result = HermesRelayEventPageV2.fromJson(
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
        effectiveCapabilities: effectiveCapabilities,
      );
    }
    afterRichPage?.call();
    return result;
  }

  @override
  Future<HermesRelayLiveSocket> openRichLive({
    required String gatewayId,
    required String deviceId,
    required String deviceGeneration,
    required int capabilityRevision,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    operations.add('open-rich-live');
    if (richLiveFailuresRemaining > 0) {
      richLiveFailuresRemaining--;
      throw const HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
      );
    }
    openedGatewayIds.add(gatewayId);
    final socket = _SessionSocket(sync: syncSocketFrames);
    sockets.add(socket);
    afterOpen?.call();
    return socket;
  }
}

final class _SessionSocket
    implements HermesRelayLiveSocket, HermesRelaySocketCloseInfo {
  _SessionSocket({bool sync = false})
    : controller = StreamController<Object?>(sync: sync);
  final StreamController<Object?> controller;
  @override
  int? closeCode;
  Object? closeError;
  Completer<void>? closeEntered;
  Completer<void>? closeRelease;
  bool _framesAccessed = false;

  bool get isClosed => controller.isClosed;

  @override
  Future<void> close() async {
    final error = closeError;
    if (error != null) throw error;
    if (!_framesAccessed) unawaited(controller.stream.drain<void>());
    await controller.close();
    closeEntered?.complete();
    await closeRelease?.future;
  }

  @override
  Stream<Object?> get frames {
    _framesAccessed = true;
    return controller.stream;
  }

  @override
  Future<void> get ready async {}
}

final class _PushSource implements HermesPushTokenSource {
  _PushSource(this.initial);

  final HermesPushToken? initial;
  final changes = StreamController<HermesPushToken?>.broadcast();

  @override
  Future<HermesPushToken?> currentToken() async => initial;

  @override
  Stream<HermesPushToken?> get tokenChanges => changes.stream;
}

final class _FirstReadHangsPushSource implements HermesPushTokenSource {
  _FirstReadHangsPushSource(this.token);

  final HermesPushToken token;
  final changes = StreamController<HermesPushToken?>.broadcast();
  final firstRead = Completer<HermesPushToken?>();
  int readCalls = 0;

  @override
  Future<HermesPushToken?> currentToken() {
    readCalls++;
    if (readCalls == 1) return firstRead.future;
    return Future.value(token);
  }

  @override
  Stream<HermesPushToken?> get tokenChanges => changes.stream;
}

final class _SequencedClientSocketConnector
    implements HermesRelaySocketConnector {
  _SequencedClientSocketConnector(this._sockets);

  final List<HermesRelayLiveSocket> _sockets;
  int connectCount = 0;

  @override
  HermesRelayLiveSocket connect({
    required Uri uri,
    required Map<String, Object> headers,
    required Duration connectTimeout,
  }) {
    final socket = _sockets[connectCount];
    connectCount++;
    return socket;
  }
}

final class _ClientReadyFailureSocket implements HermesRelayLiveSocket {
  _ClientReadyFailureSocket(this.readyError);

  final Object readyError;
  int closeCount = 0;

  @override
  Future<void> close() async {
    closeCount++;
  }

  @override
  Stream<Object?> get frames => const Stream.empty();

  @override
  Future<void> get ready => Future.error(readyError);
}

final class _SessionRelayAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    Object body;
    var status = 200;
    if (path.endsWith('/protocol')) {
      status = 404;
      body = const <String, Object?>{};
    } else if (path.endsWith('/gateways')) {
      body = {
        'gateways': [
          {
            'gatewayId': 'gateway-1',
            'state': 'active',
            'connected': true,
            'createdAt': 1,
            'channelCount': 1,
            'deviceCount': 1,
            'queuedMessageCount': 0,
            'undeliveredEventCount': 0,
            'undeliveredBytes': 0,
          },
        ],
      };
    } else if (path.endsWith('/channels')) {
      body = {
        'channels': [
          {
            'gatewayId': 'gateway-1',
            'channelId': 'channel-1',
            'displayName': 'Helper',
            'archived': false,
            'home': true,
            'createdAt': 1,
          },
        ],
      };
    } else if (path.endsWith('/devices')) {
      status = 201;
      body = {
        'deviceId': '11111111-1111-4111-8111-111111111111',
        'createdAt': 1,
      };
    } else if (path.endsWith('/events')) {
      body = {
        'events': const <Object>[],
        'nextCursor': int.parse(options.uri.queryParameters['after']!),
      };
    } else {
      status = 204;
      body = const <String, Object?>{};
    }
    return ResponseBody.fromString(
      status == 204 ? '' : jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// Records every timer the session arms so a test fires them by hand.
final class _ManualTimers {
  final all = <_ManualTimer>[];

  Timer call(Duration delay, void Function() callback) {
    final timer = _ManualTimer(delay, callback);
    all.add(timer);
    return timer;
  }

  List<_ManualTimer> get active =>
      all.where((timer) => timer.isActive).toList(growable: false);
}

final class _ManualTimer implements Timer {
  _ManualTimer(this.delay, this._callback);

  final Duration delay;
  void Function()? _callback;

  @override
  bool get isActive => _callback != null;

  @override
  int get tick => 0;

  @override
  void cancel() => _callback = null;

  void fire() {
    final callback = _callback;
    _callback = null;
    callback?.call();
  }
}
