// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/background/hermes_background_send.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/test_database.dart';

void main() {
  const retryDelays = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 16),
    Duration(seconds: 30),
    Duration(minutes: 1),
    Duration(minutes: 2),
    Duration(minutes: 5),
  ];
  late AppDatabase db;
  late DateTime clock;
  late Duration elapsed;
  late DriftHermesMessengerRepository repository;
  late _OutboxRelay relay;
  late HermesRelaySession session;
  late int clientSequence;

  setUp(() async {
    db = createTestDatabase();
    clock = DateTime.utc(2026, 9, 6, 12);
    elapsed = Duration.zero;
    clientSequence = 0;
    repository = DriftHermesMessengerRepository(
      db,
      now: () => clock,
      clientMessageIdGenerator: () => 'client-${++clientSequence}',
    )..setOutboxElapsedForTesting(() => elapsed);
    relay = _OutboxRelay();
    session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('account-one'),
        currentSupabaseUserId: () => 'account-one',
      ),
      outboxRetryDelays: retryDelays,
      now: () => clock,
      // The account write wait runs on the same controlled elapsed time.
      accountAuthority: HermesAccountAuthority(elapsed: () => elapsed),
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
  });

  tearDown(() async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    await db.close();
  });

  Future<int> conversationId() async =>
      (await db.select(db.hermesChannelBindings).getSingle()).conversationId;

  test('retiring the drain session preserves its interrupted send', () async {
    final events = <String>[];
    final cancelled = Completer<void>();
    final delivered = Completer<void>();
    Map<String, Object?>? cancellationFields;
    AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
      if (!name.startsWith('sync.hermes_outbox.') &&
          !name.startsWith('sync.hermes_background_send.') &&
          name != 'performance.bounded_operation.cancelled') {
        return;
      }
      events.add(name);
      if (name == 'sync.hermes_outbox.cancelled') cancelled.complete();
      if (name == 'sync.hermes_outbox.ok') delivered.complete();
      if (name == 'performance.bounded_operation.cancelled') {
        cancellationFields = data;
      }
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    final topologyStarted = Completer<void>();
    final resumeTopology = Completer<void>();
    relay.beforeListGateways = () {
      topologyStarted.complete();
      return resumeTopology.future;
    };
    final submitStarted = Completer<void>();
    final resumeSubmit = Completer<void>();
    relay.beforeSubmit = () {
      submitStarted.complete();
      return resumeSubmit.future;
    };
    final owner = HermesBackgroundSend(schedule: () async {});
    final wake = owner.run(() async {
      await session.synchronizeNow(backgroundDrain: true);
      return true;
    });
    await topologyStarted.future;
    final queued = await repository.queueText(
      conversationId: await conversationId(),
      text: 'Interrupted send',
    );
    await submitStarted.future;
    final retirement = session.dispose(
      cause: HermesSocketRetireCause.lifecycle,
    );
    resumeSubmit.complete();
    await cancelled.future;
    resumeTopology.complete();
    expect(await wake, isFalse);
    await retirement;

    final interrupted = await db.select(db.hermesOutboxItems).getSingle();
    expect(interrupted.state, HermesOutboxState.attempting);
    relay.beforeListGateways = null;
    relay.beforeSubmit = null;
    session = HermesRelaySession(
      repository: repository,
      relay: relay,
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('account-one'),
        currentSupabaseUserId: () => 'account-one',
      ),
      now: () => clock,
    );
    await session.start(localDeviceId: '11111111-1111-4111-8111-111111111111');
    await delivered.future;
    expect(relay.clientMessageIds, [
      queued.clientMessageId,
      queued.clientMessageId,
    ]);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    expect(events, [
      'sync.hermes_background_send.started',
      'sync.hermes_outbox.started',
      'sync.hermes_outbox.cancelled',
      'performance.bounded_operation.cancelled',
      'sync.hermes_outbox.started',
      'sync.hermes_outbox.ok',
    ]);
    expect(cancellationFields, containsPair('phase', 'drain'));
    expect(
      cancellationFields,
      containsPair('boundedEvent', 'sync_hermes_background_send_timed_out'),
    );
    expect(
      cancellationFields,
      containsPair('errorCode', 'async_operation_cancelled'),
    );
    expect(cancellationFields, containsPair('reason', 'owner_closed'));
  });

  for (final entry in <(Object?, String, String)>[
    (null, 'ok', 'accepted'),
    (
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 422,
      ),
      'permanent',
      'remote_rejected',
    ),
    (
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 500,
      ),
      'retryable',
      'network_unavailable',
    ),
    (
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 429,
      ),
      'retryable',
      'quota',
    ),
    (TimeoutException('private error detail'), 'retryable', 'timed_out'),
    (
      const HermesRelayWireException(HermesRelayWireFailure.invalidShape),
      'retryable',
      'malformed_success',
    ),
  ]) {
    test('diagnostic text send reports ${entry.$3}', () async {
      final events = <(String, Map<String, Object?>?)>[];
      AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
        if (name.startsWith('sync.hermes_outbox.')) events.add((name, data));
      });
      addTearDown(AppLogger.instance.clearBreadcrumbSink);
      relay.submitFailure = entry.$1;
      await repository.queueText(
        conversationId: await conversationId(),
        text: 'Private send text',
      );
      await _eventually(() => relay.submitCount == 1);
      await session.waitForIdle();
      expect(events, hasLength(2));
      expect(events.first.$1, 'sync.hermes_outbox.started');
      expect(events.last.$2?['outcome'], entry.$2);
      expect(events.last.$2?['reason'], entry.$3);
      if (entry.$1 != null) {
        expect(events.last.$2?['errorCode'], isNotEmpty);
        expect(events.last.$2?['errorRuntimeType'], isNotEmpty);
      }
      if (entry.$3 == 'timed_out') {
        expect(events.last.$1, 'sync.hermes_outbox.timed_out');
      }
      expect(events.toString(), isNot(contains('Private send text')));
      expect(events.toString(), isNot(contains('private error detail')));
    });
  }

  test(
    'needsReview waits for Retry and uses the same ID exactly once',
    () async {
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      final queued = await repository.queueText(
        conversationId: await conversationId(),
        text: 'failed policy send',
      );
      final attempt = (await repository.claimEligibleOutboxAttempts(
        'gateway-1',
      )).attempts.single;
      await repository.finishOutboxAttempt(
        attempt,
        const HermesOutboxOutcome.permanent(
          HermesOutboxReasonCode.remoteRejected,
        ),
      );
      await db
          .update(db.hermesOutboxItems)
          .write(
            const HermesOutboxItemsCompanion(
              state: Value(HermesOutboxState.needsReview),
            ),
          );
      await db
          .update(db.messages)
          .write(const MessagesCompanion(status: Value(MessageStatus.failed)));
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('account-one'),
          currentSupabaseUserId: () => 'account-one',
        ),
        now: () => clock,
      );
      await session.start(
        localDeviceId: '11111111-1111-4111-8111-111111111111',
      );
      await session.synchronizeNow();
      await session.waitForIdle();
      expect(relay.submitCount, 0);
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.needsReview,
      );
      expect(
        (await repository
                .watchConversationDelivery(await conversationId())
                .first)
            .messages[queued.localMessageId]!
            .canRetry,
        isTrue,
      );
      await repository.retryMessage(queued.localMessageId);
      await _eventually(() => relay.submitCount == 1);
      await session.waitForIdle();
      expect(relay.clientMessageIds, [queued.clientMessageId]);
      await expectLater(
        repository.retryMessage(queued.localMessageId),
        throwsA(anything),
      );
      await session.synchronizeNow();
      await session.waitForIdle();
      expect(relay.submitCount, 1);
      expect(await db.select(db.messages).get(), hasLength(1));
    },
  );

  test(
    'answered server failures use the complete schedule under the original ID',
    () async {
      relay.submitFailure = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 500,
      );
      await repository.queueText(
        conversationId: await conversationId(),
        text: 'keep one identity through retry',
      );

      for (var index = 0; index < retryDelays.length; index++) {
        if (index > 0) {
          elapsed += retryDelays[index - 1];
          clock = clock.add(retryDelays[index - 1]);
          await session.synchronizeNow();
        }
        await _eventually(() => relay.submitCount == index + 1);
        await session.waitForIdle();
        final item = await db.select(db.hermesOutboxItems).getSingle();
        expect(item.state, HermesOutboxState.backoff);
        expect(item.retryCount, index + 1);
        expect(item.nextAttemptAt?.toUtc(), clock.add(retryDelays[index]));
        expect(relay.clientMessageIds, everyElement('client-1'));
      }
    },
  );

  test('bounded Retry-After replaces the local delay', () async {
    relay.submitFailure = const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 429,
      code: HermesRelayErrorCode.rateLimited,
      retryAfter: Duration(hours: 1),
    );
    await repository.queueText(
      conversationId: await conversationId(),
      text: 'respect relay delay',
    );

    await _eventually(() => relay.submitCount == 1);
    await session.waitForIdle();

    final item = await db.select(db.hermesOutboxItems).getSingle();
    expect(item.state, HermesOutboxState.backoff);
    expect(item.nextAttemptAt?.toUtc(), clock.add(const Duration(hours: 1)));
  });

  test('Retry-After never shortens the existing outbox backoff', () async {
    final events = <Map<String, Object?>?>[];
    AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
      if (name == 'sync.hermes_outbox.degraded') {
        events.add(data);
      }
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    relay.submitFailure = const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 429,
      code: HermesRelayErrorCode.rateLimited,
      retryAfter: Duration(seconds: 1),
    );
    await repository.queueText(
      conversationId: await conversationId(),
      text: 'Synthetic',
    );
    await _eventually(() => relay.submitCount == 1);
    await session.waitForIdle();
    elapsed += const Duration(seconds: 1);
    clock = clock.add(const Duration(seconds: 1));
    await session.synchronizeNow();
    await _eventually(() => relay.submitCount == 2);
    await session.waitForIdle();
    final item = await db.select(db.hermesOutboxItems).getSingle();
    expect(item.nextAttemptAt?.toUtc(), clock.add(const Duration(seconds: 2)));
    expect(events, hasLength(2));
    expect(events.last?['errorCode'], 'provider_rate_limited');
  });

  test('local token unavailability retries the original ID', () async {
    relay.submitFailures.add(
      const HermesRelayTransportException(
        HermesRelayTransportFailure.unauthenticated,
      ),
    );
    await repository.queueText(
      conversationId: await conversationId(),
      text: 'wait for the local token refresh',
    );

    await _eventually(() => relay.submitCount == 1);
    await session.waitForIdle();
    var item = await db.select(db.hermesOutboxItems).getSingle();
    expect(item.state, HermesOutboxState.backoff);
    expect(item.nextAttemptAt?.toUtc(), clock.add(const Duration(seconds: 1)));

    elapsed += const Duration(seconds: 1);
    clock = clock.add(const Duration(seconds: 1));
    await session.synchronizeNow();
    await _eventually(() => relay.submitCount == 2);
    await session.waitForIdle();

    expect(relay.clientMessageIds, ['client-1', 'client-1']);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test(
    'quota is temporary, unknown 4xx is terminal, malformed success retries',
    () async {
      relay.submitFailure = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.channelQuotaExceeded,
      );
      await repository.queueText(
        conversationId: await conversationId(),
        text: 'quota work',
      );
      await _eventually(() => relay.submitCount == 1);
      await session.waitForIdle();
      var item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.backoff);
      expect(item.reasonCode, HermesOutboxReasonCode.quota);

      await db.delete(db.hermesOutboxItems).go();
      relay.submitFailure = const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 418,
      );
      await repository.queueText(
        conversationId: await conversationId(),
        text: 'unknown client error',
      );
      await _eventually(() => relay.submitCount == 2);
      await session.waitForIdle();
      item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.failed);
      expect(item.reasonCode, HermesOutboxReasonCode.remoteRejected);

      await db.delete(db.hermesOutboxItems).go();
      relay.submitFailure = const HermesRelayWireException(
        HermesRelayWireFailure.invalidType,
      );
      await repository.queueText(
        conversationId: await conversationId(),
        text: 'malformed acceptance',
      );
      await _eventually(() => relay.submitCount == 3);
      await session.waitForIdle();
      item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.backoff);
      expect(item.reasonCode, HermesOutboxReasonCode.malformedSuccess);
    },
  );

  for (final entry
      in <(String, HermesRelayTransportException, HermesOutboxReasonCode)>[
        (
          'relay 429 without a code',
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 429,
          ),
          HermesOutboxReasonCode.quota,
        ),
        (
          'relay 429 rate_limited',
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 429,
            code: HermesRelayErrorCode.rateLimited,
          ),
          HermesOutboxReasonCode.quota,
        ),
        (
          'relay mailbox full',
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 429,
            code: HermesRelayErrorCode.inboundQueueQuotaExceeded,
          ),
          HermesOutboxReasonCode.quota,
        ),
        (
          'relay 503',
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 503,
          ),
          HermesOutboxReasonCode.networkUnavailable,
        ),
        (
          'request timeout',
          const HermesRelayTransportException(
            HermesRelayTransportFailure.timedOut,
          ),
          HermesOutboxReasonCode.timedOut,
        ),
        (
          'network offline',
          const HermesRelayTransportException(
            HermesRelayTransportFailure.networkUnavailable,
          ),
          HermesOutboxReasonCode.networkUnavailable,
        ),
      ]) {
    test('text send ${entry.$1} stores ${entry.$3.name}', () async {
      relay.submitFailure = entry.$2;
      await repository.queueText(
        conversationId: await conversationId(),
        text: 'Synthetic',
      );
      await _eventually(() => relay.submitCount == 1);
      await session.waitForIdle();
      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.state, HermesOutboxState.backoff);
      expect(item.reasonCode, entry.$3);
      // Only an answered refusal spends an attempt; an unreachable relay
      // parks the gateway instead.
      expect(item.retryCount, entry.$2.statusCode == null ? 0 : 1);
      expect(relay.clientMessageIds, ['client-1']);
    });
  }
}

Future<void> _eventually(bool Function() condition) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  throw TestFailure('condition did not become true');
}

final class _OutboxRelay implements HermesRelayTransport {
  Future<void> Function()? beforeListGateways;
  Future<void> Function()? beforeSubmit;
  Object? submitFailure;
  final submitFailures = <Object>[];
  int submitCount = 0;
  final clientMessageIds = <String>[];

  @override
  Future<List<HermesRelayGateway>> listActiveGateways() async {
    await beforeListGateways?.call();
    return const [HermesRelayGateway(gatewayId: 'gateway-1', active: true)];
  }

  @override
  Future<List<HermesRelayChannel>> listChannels(String gatewayId) async =>
      const [
        HermesRelayChannel(
          gatewayId: 'gateway-1',
          channelId: 'channel-1',
          displayName: 'Helper',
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
  }) async => HermesRelayEventPage(events: const [], nextCursor: afterCursor);

  @override
  Future<void> acknowledge({
    required String gatewayId,
    required String deviceId,
    required int throughCursor,
  }) async {}

  @override
  Future<HermesRelayLiveSocket> openLive({
    required String gatewayId,
    required String deviceId,
  }) async => _OutboxSocket();

  @override
  Future<HermesRelaySubmission> submitText({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String text,
  }) async {
    submitCount++;
    clientMessageIds.add(clientMessageId);
    await beforeSubmit?.call();
    if (submitFailures.isNotEmpty) throw submitFailures.removeAt(0);
    final failure = submitFailure;
    if (failure != null) throw failure;
    return HermesRelaySubmission(
      gatewayId: gatewayId,
      channelId: channelId,
      messageId: clientMessageId,
      bufferId: 'buffer-$submitCount',
      eventId: 'event-$submitCount',
      sequence: submitCount,
    );
  }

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

final class _OutboxSocket implements HermesRelayLiveSocket {
  // A healthy live socket stays open until the session closes it. Stream.empty
  // signals an early disconnect and prevents startup recovery from settling.
  final _frames = StreamController<Object?>.broadcast();

  @override
  Future<void> get ready async {}

  @override
  Stream<Object?> get frames => _frames.stream;

  @override
  Future<void> close() async => _frames.close();
}
