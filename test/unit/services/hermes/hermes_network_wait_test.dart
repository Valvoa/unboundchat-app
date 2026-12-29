// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/hermes/hermes_transfer_admission.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/hermes_media_relay_fixture.dart'
    show MediaRelayFixture;
import '../../../helpers/silent_error_log_capture.dart';
import '../../../helpers/test_database.dart';

const _id = '11111111-1111-4111-8111-111111111111';
const _channel = '33333333-3333-4333-8333-333333333333';
const _asset = HermesMediaAssetVersion(
  '22222222-2222-4222-8222-222222222222',
  1,
);

void main() {
  late AppDatabase db;
  late DateTime now;
  late DriftHermesMessengerRepository repository;
  late MediaRelayFixture relay;
  late HermesRelaySession session;
  late int conversationId;
  var parkReconnect = false;
  final parkedTimers = <_ManualTimer>[];
  void Function()? onTopologyApplied;

  HermesRelaySession createSession() => HermesRelaySession(
    repository: repository,
    relay: relay,
    mediaVault: _Vault(),
    now: () => now,
    // A long timer makes reconnect bypass observable without wall-clock waits.
    outboxRetryDelays: const [Duration(minutes: 5)],
    reconnectDelays: const [Duration(milliseconds: 10)],
    timerFactory: (delay, callback) {
      if (!parkReconnect) return Timer(delay, callback);
      final timer = _ManualTimer(delay, callback);
      parkedTimers.add(timer);
      return timer;
    },
    acceptedCapabilities: {
      ...hermesRelaySupportedCapabilities,
      HermesRelayProtocolCapability.privateMedia,
    },
    identityGuard: SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated('synthetic'),
      currentSupabaseUserId: () => 'synthetic',
    ),
    signals: (
      topologyApplied: (_, _) => onTopologyApplied?.call(),
      synchronized: () {},
    ),
  );

  setUp(() async {
    onTopologyApplied = null;
    db = createTestDatabase();
    now = DateTime.utc(2026, 10, 17, 11, 43);
    final clockStart = now;
    repository = DriftHermesMessengerRepository(db, now: () => now)
      ..setOutboxElapsedForTesting(() => now.difference(clockStart));
    relay = MediaRelayFixture();
    parkReconnect = false;
    parkedTimers.clear();
    session = createSession();
    await session.start(localDeviceId: _id);
    await session.waitForIdle();
    conversationId = (await repository.findConversationId(
      gatewayId: _id,
      channelId: _channel,
    ))!;
    await db
        .into(db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: _asset.assetId,
            generation: 1,
            direction: HermesMessageDirection.outbound,
            kind: HermesMediaKind.document,
            mimeType: 'text/plain',
            displayName: 'Synthetic.txt',
            plaintextSize: const Value(3),
            plaintextSha256: Value(sha256.convert([1, 2, 3]).toString()),
            localName: '${_asset.assetId}.uhm',
            localCiphertextSize: const Value(163),
            localCiphertextSha256: Value('ab' * 32),
            envelopeVersion: const Value(1),
            keyVersion: const Value(1),
            state: HermesMediaAssetState.ready,
            createdAt: now,
            updatedAt: now,
          ),
        );
  });

  tearDown(() async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    await db.close();
  });

  Future<void> waiting(HermesQueuedText queued) async {
    await session.waitForIdle();
    final delivery =
        (await repository.watchConversationDelivery(conversationId).first)
            .messages[queued.localMessageId]!;
    expect(delivery.status, HermesMessageDeliveryStatus.queued);
    expect(delivery.canRetry, isFalse);
    expect(delivery.canCancel, isTrue);
    final item = await db.select(db.hermesOutboxItems).getSingle();
    expect(item.state, HermesOutboxState.backoff);
    expect(item.retryCount, 0, reason: 'offline waits must not spend attempts');
    expect(item.firstAttemptAt?.toUtc(), DateTime.utc(2026, 10, 17, 11, 43));
  }

  test(
    'an unreachable relay parks sends behind the four-second reconnect probe',
    () async {
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      final timers = <_ManualTimer>[];
      session = HermesRelaySession(
        repository: repository,
        relay: relay,
        mediaVault: _Vault(),
        now: () => now,
        outboxRetryDelays: const [Duration(seconds: 1)],
        reconnectDelays: const [Duration(seconds: 1)],
        acceptedCapabilities: {
          ...hermesRelaySupportedCapabilities,
          HermesRelayProtocolCapability.privateMedia,
        },
        timerFactory: (delay, callback) {
          final timer = _ManualTimer(delay, callback);
          timers.add(timer);
          return timer;
        },
        identityGuard: SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('synthetic'),
          currentSupabaseUserId: () => 'synthetic',
        ),
      );
      await session.start(localDeviceId: _id);
      await session.waitForIdle();
      relay.reachabilityFailure = relay.textFailure =
          const HermesRelayTransportException(
            HermesRelayTransportFailure.networkUnavailable,
          );
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'Synthetic total outage',
      );
      await _until(() => relay.textSent.isNotEmpty);
      while ((await db.select(db.hermesOutboxItems).getSingle()).state ==
          HermesOutboxState.attempting) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await repository.resumeWaitingOutbox(_id);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(
        relay.textSent,
        hasLength(1),
        reason: 'offline must not hammer content sends',
      );
      for (var pass = 0; pass < 10; pass++) {
        final timer = timers.singleWhere((timer) => timer.isActive);
        // Fast offline recovery caps read-only probes at four seconds while
        // content sends stay parked. Jitter shortens the cap by at most 25%.
        expect(timer.delay, lessThanOrEqualTo(const Duration(seconds: 4)));
        if (pass >= 2) {
          expect(timer.delay, greaterThanOrEqualTo(const Duration(seconds: 3)));
        }
        now = now.add(timer.delay);
        timer.fire();
        await session.waitForIdle();
        expect(relay.textSent, hasLength(1));
        await waiting(queued);
      }
      relay.reachabilityFailure = relay.textFailure = null;
      timers.singleWhere((timer) => timer.isActive).fire();
      await session.waitForIdle();
      expect(relay.textSent, hasLength(2));
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  Future<HermesQueuedText> parkText() async {
    parkReconnect = true;
    relay.reachabilityFailure = relay.textFailure =
        const HermesRelayTransportException(
          HermesRelayTransportFailure.networkUnavailable,
        );
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'Synthetic parked text',
    );
    await _until(() => relay.textSent.isNotEmpty);
    await waiting(queued);
    relay.reachabilityFailure = relay.textFailure = null;
    return queued;
  }

  test('a background drain leaves a parked reconnect to its timer', () async {
    final queued = await parkText();
    final reconnect = parkedTimers.singleWhere((timer) => timer.isActive);
    final registrations = relay.profileReads;

    await session.synchronizeNow(backgroundDrain: true);
    await waiting(queued);

    expect(reconnect.isActive, isTrue);
    expect(relay.profileReads, registrations);
    expect(relay.textSent, hasLength(1));

    reconnect.fire();
    await session.waitForIdle();
    expect(relay.textSent, hasLength(2));
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test('a background drain reconciles a parked gateway whose reconnect waits '
      'for the foreground', () async {
    await parkText();
    session.setLiveSuspended(true);
    expect(parkedTimers.where((timer) => timer.isActive), isEmpty);

    await session.synchronizeNow(backgroundDrain: true);
    await session.waitForIdle();

    expect(relay.textSent, hasLength(2));
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test('a background drain sends parked text when suspension cancels its '
      'reconnect during the pass', () async {
    await parkText();
    final drain = session.synchronizeNow(backgroundDrain: true);
    session.setLiveSuspended(true);
    expect(parkedTimers.where((timer) => timer.isActive), isEmpty);
    await drain;
    await session.waitForIdle();

    expect(relay.textSent, hasLength(2));
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test('a background drain sends parked text when its running reconnect cannot '
      'attach a socket', () async {
    await parkText();
    final entered = relay.registrationEntered = Completer<void>();
    final release = relay.registrationRelease = Completer<void>();
    parkedTimers.singleWhere((timer) => timer.isActive).fire();
    await entered.future;
    session.setLiveSuspended(true);

    final drain = session.synchronizeNow(backgroundDrain: true);
    release.complete();
    await drain;
    await session.waitForIdle();

    expect(relay.textSent, hasLength(2));
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  for (final suspend in ['at once', 'later', 'never']) {
    test('a background drain that joins a running reconnect sends parked text '
        'when suspension comes $suspend', () async {
      final queued = await parkText();
      final entered = relay.registrationEntered = Completer<void>();
      final release = relay.registrationRelease = Completer<void>();
      parkedTimers.singleWhere((timer) => timer.isActive).fire();
      await entered.future;

      final passApplied = Completer<void>();
      onTopologyApplied = passApplied.complete;
      final drain = session.synchronizeNow(backgroundDrain: true);
      if (suspend == 'at once') session.setLiveSuspended(true);
      // The drain's own pass, not its end: it may wait for the held reply.
      await passApplied.future;
      onTopologyApplied = null;
      if (suspend == 'later') session.setLiveSuspended(true);
      expect(relay.textSent, hasLength(1));
      release.complete();
      await drain;
      await session.waitForIdle();

      expect(relay.textSent, hasLength(2));
      expect(relay.textSent.last.clientMessageId, queued.clientMessageId);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    });
  }

  test('a background drain sends parked text when suspension cancels the retry '
      'of a failed reconnect', () async {
    final queued = await parkText();
    // The probe succeeds, then the registration fails and pauses the gateway.
    relay.registrationRelease = Completer<void>()
      ..future.ignore()
      ..completeError(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.networkUnavailable,
        ),
      );
    parkedTimers.singleWhere((timer) => timer.isActive).fire();
    await waiting(queued);
    relay.registrationRelease = null;

    final drain = session.synchronizeNow(backgroundDrain: true);
    session.setLiveSuspended(true);
    expect(parkedTimers.where((timer) => timer.isActive), isEmpty);
    await drain;
    await session.waitForIdle();

    expect(relay.textSent, hasLength(2));
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  for (final running in [true, false]) {
    test('a background drain sends parked text when the profile read of a '
        '${running ? 'running' : 'settled'} reconnect fails', () async {
      final queued = await parkText();
      relay.nextProfileFailure = const HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
      );
      final entered = relay.registrationEntered = Completer<void>();
      final release = relay.registrationRelease = Completer<void>();
      parkedTimers.singleWhere((timer) => timer.isActive).fire();
      await entered.future;
      if (!running) {
        release.complete();
        await waiting(queued);
      }

      final drain = session.synchronizeNow(backgroundDrain: true);
      session.setLiveSuspended(true);
      if (running) release.complete();
      await drain;
      await session.waitForIdle();

      expect(relay.nextProfileFailure, isNull);
      expect(relay.textSent, hasLength(2));
      expect(relay.textSent.last.clientMessageId, queued.clientMessageId);
      expect(relay.textSent.last.channelId, _channel);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    });
  }

  for (final (status, code) in [
    (429, HermesRelayErrorCode.rateLimited),
    (503, HermesRelayErrorCode.temporarilyUnavailable),
  ]) {
    for (final suspend in [
      'before the drain',
      'before the rejection',
      'after the rejection',
    ]) {
      test('a background drain keeps the wait of a $status when suspension '
          'comes $suspend', () async {
        final queued = await parkText();
        final entered = relay.registrationEntered = Completer<void>();
        final release = relay.registrationRelease = Completer<void>();
        parkedTimers.singleWhere((timer) => timer.isActive).fire();
        await entered.future;
        final registrations = relay.registrations;
        void reject() {
          relay.registrationRelease = null;
          release.completeError(
            HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              statusCode: status,
              code: code,
              retryAfter: const Duration(seconds: 90),
            ),
          );
        }

        if (suspend == 'after the rejection') {
          reject();
          await waiting(queued);
        }
        if (suspend == 'before the drain') session.setLiveSuspended(true);
        final drain = session.synchronizeNow(backgroundDrain: true);
        session.setLiveSuspended(true);
        if (suspend != 'after the rejection') reject();
        await drain;
        await waiting(queued);
        now = now.add(const Duration(seconds: 89));
        await session.synchronizeNow(backgroundDrain: true);
        await waiting(queued);
        expect(relay.registrations, registrations);
        expect(relay.textSent, hasLength(1));

        now = now.add(const Duration(seconds: 1));
        await session.synchronizeNow(backgroundDrain: true);
        await session.waitForIdle();
        expect(relay.registrations, registrations + 1);
        expect(relay.textSent, hasLength(2));
        expect(relay.textSent.last.clientMessageId, queued.clientMessageId);
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      });
    }
  }

  test('a background drain refreshes a gateway that the full pass it joins '
      'already failed', () async {
    final queued = await parkText();
    session.setLiveSuspended(true);
    relay.nextProfileFailure = const HermesRelayTransportException(
      HermesRelayTransportFailure.networkUnavailable,
    );
    late final Future<void> drain;
    onTopologyApplied = () {
      onTopologyApplied = null;
      expect(relay.nextProfileFailure, isNull);
      drain = session.synchronizeNow(backgroundDrain: true);
    };
    await session.synchronizeNow();
    await drain;
    await session.waitForIdle();

    expect(relay.textSent, hasLength(2));
    expect(relay.textSent.last.clientMessageId, queued.clientMessageId);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test('a background drain opens a gateway whose channels the full pass it '
      'joins could not read', () async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'Synthetic text without a gateway',
    );
    relay.beforeListChannels = () async =>
        throw const HermesRelayTransportException(
          HermesRelayTransportFailure.networkUnavailable,
        );
    session = createSession();
    await session.start(localDeviceId: _id);
    await session.waitForIdle();
    expect(relay.textSent, isEmpty);
    late final Future<void> drain;
    onTopologyApplied = () {
      onTopologyApplied = null;
      relay.beforeListChannels = null;
      drain = session.synchronizeNow(backgroundDrain: true);
    };
    await session.synchronizeNow();
    await drain;
    await session.waitForIdle();

    expect(relay.textSent.single.clientMessageId, queued.clientMessageId);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  for (final retryAfter in [null, const Duration(seconds: 90)]) {
    test(
      'a background drain refreshes a ready gateway that the full pass it '
      'joins then fails${retryAfter == null ? '' : ', after the server wait'}',
      () async {
        session.setLiveSuspended(true);
        relay.nextProfileFailure = HermesRelayTransportException(
          retryAfter == null
              ? HermesRelayTransportFailure.networkUnavailable
              : HermesRelayTransportFailure.remoteRejected,
          statusCode: retryAfter == null ? null : 429,
          code: retryAfter == null ? null : HermesRelayErrorCode.rateLimited,
          retryAfter: retryAfter,
        );
        final entered = relay.registrationEntered = Completer<void>();
        final release = relay.registrationRelease = Completer<void>();
        final registrations = relay.registrations;
        late final Future<void> drain;
        relay.beforeListChannels = () async {
          relay.beforeListChannels = null;
          drain = session.synchronizeNow(backgroundDrain: true);
        };
        final full = session.synchronizeNow();
        await entered.future;
        // The pass has paused the gateway, so the text cannot leave before it.
        final queued = await repository.queueText(
          conversationId: conversationId,
          text: 'Synthetic text behind a full pass',
        );
        release.complete();
        await full;
        await drain;
        await session.waitForIdle();
        expect(relay.nextProfileFailure, isNull);

        if (retryAfter != null) {
          expect(relay.registrations, registrations + 1);
          expect(relay.textSent, isEmpty);
          now = now.add(retryAfter);
          await session.synchronizeNow(backgroundDrain: true);
          await session.waitForIdle();
        }
        expect(relay.registrations, registrations + 2);
        expect(relay.textSent.single.clientMessageId, queued.clientMessageId);
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      },
    );
  }

  for (final reconnect in [
    'succeeds',
    'fails to register',
    'fails to read its profile',
    'is told to wait',
    'is told to wait, without another drain',
  ]) {
    test('a background drain sends text queued behind a reconnect that starts '
        'during its pass and $reconnect', () async {
      final firstRelease = Completer<void>();
      final list = (entered: Completer<void>(), release: Completer<void>());
      final registered = Completer<void>();
      addTearDown(() {
        for (final hold in [firstRelease, list.release, registered]) {
          if (!hold.isCompleted) hold.complete();
        }
      });
      relay.beforeTextDispatch = () {
        relay.beforeTextDispatch = null;
        return firstRelease.future;
      };
      final first = await repository.queueText(
        conversationId: conversationId,
        text: 'Synthetic text in flight',
      );
      await _until(() => relay.textEntered.isNotEmpty);

      // The pass has chosen to keep the healthy gateway once it reads the list.
      relay.nextGatewayListHold = list;
      final drain = session.synchronizeNow(backgroundDrain: true);
      await list.entered.future;

      parkReconnect = true;
      final entered = relay.registrationEntered = Completer<void>();
      relay.registrationRelease = registered;
      await relay.sockets.last.close();
      await _until(() => parkedTimers.any((timer) => timer.isActive));
      final profileReads = relay.profileReads;
      parkedTimers.singleWhere((timer) => timer.isActive).fire();
      await entered.future;
      final second = await repository.queueText(
        conversationId: conversationId,
        text: 'Synthetic text behind the reconnect',
      );
      session.setLiveSuspended(true);

      const lost = HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
      );
      relay.registrationRelease = null;
      switch (reconnect) {
        case 'fails to register':
          registered.completeError(lost);
        case 'is told to wait' || 'is told to wait, without another drain':
          registered.completeError(
            const HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              statusCode: 429,
              code: HermesRelayErrorCode.rateLimited,
              retryAfter: Duration(seconds: 90),
            ),
          );
        case 'fails to read its profile':
          relay.nextProfileFailure = lost;
          registered.complete();
          await _until(() => relay.nextProfileFailure == null);
        default:
          registered.complete();
          await _until(() => relay.profileReads > profileReads);
      }
      firstRelease.complete();
      if (reconnect != 'succeeds') {
        final pending = await db
            .select(db.hermesOutboxItems)
            .watch()
            .firstWhere((items) => items.length == 1);
        expect(pending.single.state, HermesOutboxState.queued);
        expect(pending.single.firstAttemptAt, isNull);
        expect(relay.textEntered.single.clientMessageId, first.clientMessageId);
        // Only a reconnect that registered got as far as the profile.
        expect(
          relay.profileReads,
          profileReads + (reconnect == 'fails to read its profile' ? 1 : 0),
        );
      }

      list.release.complete();
      await drain;
      await session.waitForIdle();
      if (reconnect == 'is told to wait') {
        now = now.add(const Duration(seconds: 89));
        await session.synchronizeNow(backgroundDrain: true);
        await session.waitForIdle();
        expect(relay.textEntered, hasLength(1));
        now = now.add(const Duration(seconds: 1));
        await session.synchronizeNow(backgroundDrain: true);
        await session.waitForIdle();
      } else if (reconnect == 'is told to wait, without another drain') {
        expect(relay.textEntered, hasLength(1));
        now = now.add(const Duration(seconds: 90));
        parkedTimers.singleWhere((timer) => timer.isActive).fire();
        await session.waitForIdle();
      }

      expect(first.clientMessageId, isNot(second.clientMessageId));
      expect(
        relay.textSent.map((action) => action.clientMessageId),
        unorderedEquals([first.clientMessageId, second.clientMessageId]),
      );
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    });
  }

  /// Leaves one text parked and one queued behind a reconnect that the relay
  /// refuses for 20 seconds, after a single drain of the suspended session.
  Future<List<String>> drainOnceIntoRefusal(
    int status,
    HermesRelayErrorCode code,
  ) async {
    final parked = await parkText();
    final entered = relay.registrationEntered = Completer<void>();
    final release = relay.registrationRelease = Completer<void>();
    parkedTimers.singleWhere((timer) => timer.isActive).fire();
    await entered.future;
    session.setLiveSuspended(true);
    final drain = session.synchronizeNow(backgroundDrain: true);
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'Synthetic text behind the refusal',
    );
    relay.registrationRelease = null;
    release.completeError(
      HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: status,
        code: code,
        retryAfter: const Duration(seconds: 20),
      ),
    );
    await drain;
    await session.waitForIdle();
    expect(relay.textSent, hasLength(1));
    return [parked.clientMessageId, queued.clientMessageId];
  }

  Future<void> expectSentOnce(List<String> ids) async {
    // The first entry is the attempt that lost the network and parked.
    expect(
      relay.textSent.skip(1).map((action) => action.clientMessageId),
      unorderedEquals(ids),
    );
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    expect(parkedTimers.where((timer) => timer.isActive), isEmpty);
  }

  for (final (status, code) in [
    (429, HermesRelayErrorCode.rateLimited),
    (503, HermesRelayErrorCode.temporarilyUnavailable),
  ]) {
    test('one background drain sends every text after the wait of a '
        '$status', () async {
      final ids = await drainOnceIntoRefusal(status, code);
      final registrations = relay.registrations;
      final followUp = parkedTimers.singleWhere((timer) => timer.isActive);
      expect(followUp.delay, const Duration(seconds: 20));

      // A timer that runs ahead of the clock must not contact the relay.
      now = now.add(const Duration(seconds: 19));
      followUp.fire();
      await session.waitForIdle();
      expect(relay.registrations, registrations);
      expect(relay.textSent, hasLength(1));

      now = now.add(const Duration(seconds: 1));
      parkedTimers.singleWhere((timer) => timer.isActive).fire();
      await session.waitForIdle();

      expect(relay.registrations, registrations + 1);
      await expectSentOnce(ids);
    });
  }

  for (final (status, code) in [
    (429, HermesRelayErrorCode.rateLimited),
    (503, HermesRelayErrorCode.temporarilyUnavailable),
  ]) {
    for (final during in ['channel read', 'wait for the reconnect']) {
      test('one background drain keeps the wait of a $status that a running '
          'reconnect meets during its $during', () async {
        parkReconnect = true;
        final entered = relay.registrationEntered = Completer<void>();
        final release = relay.registrationRelease = Completer<void>();
        await relay.sockets.last.close();
        await _until(() => parkedTimers.any((timer) => timer.isActive));
        parkedTimers.singleWhere((timer) => timer.isActive).fire();
        await entered.future;
        // Never attempted, so no parked send marks the gateway.
        final queued = await repository.queueText(
          conversationId: conversationId,
          text: 'Synthetic first text',
        );
        final registrations = relay.registrations;
        void refuse() {
          relay.registrationRelease = null;
          release.completeError(
            HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              statusCode: status,
              code: code,
              retryAfter: const Duration(seconds: 20),
            ),
          );
        }

        final reading = Completer<void>();
        relay.beforeListChannels = () async {
          relay.beforeListChannels = null;
          if (during == 'channel read') refuse();
          reading.complete();
        };
        session.setLiveSuspended(true);
        final drain = session.synchronizeNow(backgroundDrain: true);
        await reading.future;
        if (during != 'channel read') refuse();
        await drain;
        await session.waitForIdle();
        expect(relay.registrations, registrations);
        expect(relay.textEntered, isEmpty);

        final followUp = parkedTimers.singleWhere((timer) => timer.isActive);
        expect(followUp.delay, const Duration(seconds: 20));
        now = now.add(followUp.delay);
        followUp.fire();
        await session.waitForIdle();
        expect(relay.registrations, registrations + 1);
        expect(relay.textSent.single.clientMessageId, queued.clientMessageId);
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
        expect(parkedTimers.where((timer) => timer.isActive), isEmpty);
      });
    }
  }

  for (final wait in [null, const Duration(seconds: 20)]) {
    test('one background drain sends parked text when suspension cancels its '
        'reconnect after the drain${wait == null ? '' : ', once the server '
                  'wait ends'}', () async {
      final parked = await parkText();
      if (wait != null) {
        relay.registrationRelease = Completer<void>()
          ..future.ignore()
          ..completeError(
            HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              statusCode: 429,
              code: HermesRelayErrorCode.rateLimited,
              retryAfter: wait,
            ),
          );
        parkedTimers.singleWhere((timer) => timer.isActive).fire();
        await waiting(parked);
        relay.registrationRelease = null;
      }
      await session.synchronizeNow(backgroundDrain: true);
      await waiting(parked);
      final registrations = relay.registrations;
      final reconnect = parkedTimers.singleWhere((timer) => timer.isActive);

      session.setLiveSuspended(true);
      expect(reconnect.isActive, isFalse);
      final followUp = parkedTimers.singleWhere((timer) => timer.isActive);
      expect(followUp.delay, wait ?? Duration.zero);
      expect(relay.registrations, registrations);
      now = now.add(followUp.delay);
      followUp.fire();
      await session.waitForIdle();

      expect(relay.registrations, registrations + 1);
      await expectSentOnce([parked.clientMessageId]);
    });
  }

  test('one background drain sends parked text when suspension comes during '
      'the reconnect it left to a timer', () async {
    final parked = await parkText();
    await session.synchronizeNow(backgroundDrain: true);
    final entered = relay.registrationEntered = Completer<void>();
    final release = relay.registrationRelease = Completer<void>();
    parkedTimers.singleWhere((timer) => timer.isActive).fire();
    await entered.future;
    session.setLiveSuspended(true);
    parkedTimers.singleWhere((timer) => timer.isActive).fire();
    release.complete();
    await session.waitForIdle();

    await expectSentOnce([parked.clientMessageId]);
  });

  test('one background drain follows up a send that starts after it and loses '
      'the network', () async {
    parkReconnect = true;
    session.setLiveSuspended(true);
    await session.synchronizeNow(backgroundDrain: true);
    await session.waitForIdle();
    expect(parkedTimers.where((timer) => timer.isActive), isEmpty);
    final registrations = relay.registrations;

    final parked = await parkText();
    expect(relay.registrations, registrations);
    parkedTimers.singleWhere((timer) => timer.isActive).fire();
    await session.waitForIdle();

    expect(relay.registrations, registrations + 1);
    await expectSentOnce([parked.clientMessageId]);
  });

  for (final refused in ['gateway list', 'registration']) {
    test('a background drain follows up once when its $refused is refused '
        'again', () async {
      await drainOnceIntoRefusal(429, HermesRelayErrorCode.rateLimited);
      final registrations = relay.registrations;
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      const refusal = HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 503,
        code: HermesRelayErrorCode.temporarilyUnavailable,
        retryAfter: Duration(seconds: 20),
      );
      if (refused == 'gateway list') {
        relay.reachabilityFailure = refusal;
      } else {
        relay.registrationRelease = Completer<void>()
          ..future.ignore()
          ..completeError(refusal);
      }
      now = now.add(const Duration(seconds: 20));
      parkedTimers.singleWhere((timer) => timer.isActive).fire();
      await session.waitForIdle();

      expect(parkedTimers.where((timer) => timer.isActive), isEmpty);
      expect(
        relay.registrations,
        registrations + (refused == 'registration' ? 1 : 0),
      );
      expect(relay.textSent, hasLength(1));
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(2));
      expect(
        logs.lines.where(
          (line) =>
              line.contains('name=drain_follow_up') ||
              line.contains('name=gateway_registration'),
        ),
        [
          allOf(
            contains('event=sync.hermes_session.degraded'),
            contains('httpStatus=503'),
          ),
        ],
      );
    });
  }

  for (final end in ['resume', 'dispose']) {
    test('$end cancels the follow-up of a background drain', () async {
      final ids = await drainOnceIntoRefusal(
        429,
        HermesRelayErrorCode.rateLimited,
      );
      final followUp = parkedTimers.singleWhere((timer) => timer.isActive);
      if (end == 'dispose') {
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        expect(parkedTimers.where((timer) => timer.isActive), isEmpty);
        return;
      }
      session.setLiveSuspended(false);
      expect(followUp.isActive, isFalse);
      parkedTimers.singleWhere((timer) => timer.isActive).fire();
      await session.waitForIdle();
      await expectSentOnce(ids);
    });
  }

  test('a failed live socket still allows a fresh HTTP send', () async {
    parkReconnect = true;
    relay.failLive(
      const HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
      ),
    );
    await session.waitForIdle();
    await repository.queueText(
      conversationId: conversationId,
      text: 'Synthetic HTTP still works',
    );
    await session.waitForIdle();
    expect(relay.textSent, hasLength(1));
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test(
    'text waits through six offline attempts, then reconnect sends once',
    () async {
      relay.textFailure = const HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
      );
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'Synthetic offline text',
      );
      for (var attempt = 0; attempt < 6; attempt++) {
        await _until(() => relay.textSent.length >= attempt + 1);
        await waiting(queued);
        if (attempt < 5) {
          now = now.add(const Duration(minutes: 6));
          await session.synchronizeNow();
        }
      }
      // Resume/reachability must skip the five-minute retry floor.
      final failedAttempts = relay.textSent.length;
      relay.textFailure = null;
      await session.synchronizeNow();
      await session.waitForIdle();
      expect(relay.textSent, hasLength(failedAttempts + 1));
      expect(relay.textSent.map((a) => a.clientMessageId).toSet(), {
        queued.clientMessageId,
      });
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      await session.synchronizeNow();
      await session.waitForIdle();
      expect(relay.textSent, hasLength(failedAttempts + 1));
    },
  );

  for (final type in [
    DioExceptionType.connectionError,
    DioExceptionType.connectionTimeout,
  ]) {
    test(
      'media $type waits through six offline attempts and reconnect',
      () async {
        Object failure() => DioException(
          requestOptions: RequestOptions(path: '/synthetic'),
          type: type,
          error: const SocketException('Synthetic DNS failure'),
        );
        relay.media.contextFailure = failure();
        relay.media.repeatContextFailure = true;
        final queued = await repository.queueMedia(
          conversationId: conversationId,
          asset: _asset,
          caption: 'Synthetic photo question',
        );
        for (var attempt = 0; attempt < 6; attempt++) {
          await _until(() => relay.media.contextCalls >= attempt + 1);
          await waiting(queued);
          expect(relay.media.uploads, isEmpty);
          if (attempt < 5) {
            now = now.add(const Duration(minutes: 6));
            await session.synchronizeNow();
          }
        }
        relay.media.contextFailure = null;
        await session.synchronizeNow();
        await _until(() => relay.media.uploads.length == 1);
        relay.media.release(0);
        await session.waitForIdle();
        expect(relay.media.sent, hasLength(1));
        expect(
          relay.media.sent.single.json['clientMessageId'],
          queued.clientMessageId,
        );
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
        await session.synchronizeNow();
        expect(relay.media.sent, hasLength(1));
      },
    );
  }

  test('reset during upload restarts the same action on reconnect', () async {
    final queued = await repository.queueMedia(
      conversationId: conversationId,
      asset: _asset,
    );
    await _until(() => relay.media.uploads.length == 1);
    final actionId = relay.media.uploads.single.action;
    relay.media.failUpload(0, const SocketException('Synthetic reset'));
    await waiting(queued);
    final interrupted = (await repository.loadOutboundMedia(
      queued.localMessageId,
    ))!;
    expect(interrupted.state, HermesMediaTransferState.outcomeUnknown);
    expect(interrupted.remoteStartedAt, isNotNull);
    await session.synchronizeNow();
    await _until(() => relay.media.uploads.length == 2);
    expect(relay.media.uploads.last.action, actionId);
    expect(relay.media.statusCalls, 1);
    relay.media.release(1);
    await session.waitForIdle();
    expect(relay.media.sent, hasLength(1));
    expect(
      relay.media.sent.single.json['clientMessageId'],
      queued.clientMessageId,
    );
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test(
    'live reconnect recovers a lost commit reply without sending again',
    () async {
      relay.media.loseFirstSendReply = true;
      final queued = await repository.queueMedia(
        conversationId: conversationId,
        asset: _asset,
      );
      await _until(() => relay.media.uploads.length == 1);
      relay.media.release(0);
      await waiting(queued);
      expect(relay.media.sent, hasLength(1));
      await relay.sockets.last.close();
      await _until(() => relay.media.statusCalls == 1);
      await session.waitForIdle();
      expect(relay.media.sent, hasLength(1));
      expect(relay.media.uploads, hasLength(1));
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  test('unknown commit at 28 days stays in review after reconnect', () async {
    relay.media.loseFirstSendReply = true;
    final queued = await repository.queueMedia(
      conversationId: conversationId,
      asset: _asset,
    );
    await _until(() => relay.media.uploads.length == 1);
    relay.media.release(0);
    await waiting(queued);
    now = now.add(const Duration(days: 28));
    await session.synchronizeNow();
    await session.waitForIdle();
    final delivery =
        (await repository.watchConversationDelivery(conversationId).first)
            .messages[queued.localMessageId]!;
    expect(delivery.status, HermesMessageDeliveryStatus.needsReview);
    expect(delivery.canRetry, isFalse);
    expect(relay.media.sent, hasLength(1));
    expect(relay.media.uploads, hasLength(1));
    expect(relay.media.statusCalls, 0);
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.needsReview,
    );
  });

  test(
    'a retry and an unsent release cannot restart the safety clock',
    () async {
      relay.textFailure = const HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
      );
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'Synthetic safety clock',
      );
      await _until(() => relay.textSent.isNotEmpty);
      await waiting(queued);
      await session.dispose(cause: HermesSocketRetireCause.lifecycle);
      now = now.add(const Duration(days: 1));
      await repository.cancelMessage(queued.localMessageId);
      await repository.retryMessage(queued.localMessageId);
      final attempt = (await repository.claimEligibleOutboxAttempts(
        _id,
      )).attempts.single;
      expect(attempt.retryCount, 1);
      expect(await repository.releaseUnsentOutboxAttempt(attempt), isTrue);
      final item = await db.select(db.hermesOutboxItems).getSingle();
      expect(item.firstAttemptAt?.toUtc(), DateTime.utc(2026, 10, 17, 11, 43));
      now = now.add(const Duration(days: 27));
      expect(
        (await repository.claimEligibleOutboxAttempts(_id)).attempts,
        isEmpty,
      );
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.needsReview,
      );
    },
  );

  test('connection recovery keeps the server Retry-After floor', () async {
    relay.textFailure = const HermesRelayTransportException(
      HermesRelayTransportFailure.remoteRejected,
      statusCode: 429,
      code: HermesRelayErrorCode.rateLimited,
      retryAfter: Duration(hours: 1),
    );
    await repository.queueText(
      conversationId: conversationId,
      text: 'Synthetic throttle',
    );
    await _until(() => relay.textSent.isNotEmpty);
    await session.waitForIdle();
    relay.textFailure = null;
    await session.synchronizeNow();
    await session.waitForIdle();
    expect(relay.textSent, hasLength(1));
    final item = await db.select(db.hermesOutboxItems).getSingle();
    expect(item.nextAttemptAt?.toUtc(), now.add(const Duration(hours: 1)));
    expect(item.retryCount, 1);
  });

  test(
    'media readiness rejection keeps its action and retries without delay',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      var first = true;
      final wire = _Adapter();
      final adapter = HermesTransferHttpClientAdapter(
        delegate: wire,
        baseUri: Uri.parse('https://relay.example.test'),
      );
      relay.media.consumeUpload = (source) async {
        if (first) {
          first = false;
          entered.complete();
          await release.future;
        }
        await adapter.fetch(
          RequestOptions(
            path: 'https://relay.example.test/v1/relay/gateways/$_id/media',
            method: 'POST',
          ),
          source.map(Uint8List.fromList),
          null,
        );
      };
      final queued = await repository.queueMedia(
        conversationId: conversationId,
        asset: _asset,
      );
      await entered.future;
      final original = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      relay.registrationEntered = Completer<void>();
      relay.registrationRelease = Completer<void>();
      final refresh = session.synchronizeNow();
      await relay.registrationEntered!.future;
      release.complete();
      HermesOutboxItem? released;
      for (var n = 0; n < 300; n++) {
        released = await db.select(db.hermesOutboxItems).getSingle();
        if (released.state != HermesOutboxState.attempting) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      try {
        expect(wire.calls, 0);
        expect(released!.retryCount, 0);
        expect(released.nextAttemptAt?.toUtc(), now);
        expect(released.firstAttemptAt, isNotNull);
      } finally {
        relay.registrationRelease!.complete();
        await refresh;
      }
      await _until(() => relay.media.uploads.length == 1);
      expect(relay.media.uploads.single.action, original.mediaActionId);
      relay.media.release(0);
      await session.waitForIdle();
      expect(relay.media.sent, hasLength(1));
      expect(wire.calls, 1);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );

  test(
    'a later rejected dispatch cannot erase an earlier unknown send',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final wire = _Adapter();
      final adapter = HermesTransferHttpClientAdapter(
        delegate: wire,
        baseUri: Uri.parse('https://relay.example.test'),
      );
      Future<void> dispatch() => adapter
          .fetch(
            RequestOptions(
              path: 'https://relay.example.test/v1/relay/gateways/$_id/actions',
              method: 'POST',
              data: {'type': 'send_text'},
            ),
            null,
            null,
          )
          .then((_) {});
      relay.beforeTextDispatch = () async {
        relay.beforeTextDispatch = null;
        await dispatch();
        entered.complete();
        await release.future;
        await dispatch();
      };
      await repository.queueText(
        conversationId: conversationId,
        text: 'Synthetic unknown first send',
      );
      await entered.future;
      relay.registrationEntered = Completer<void>();
      relay.registrationRelease = Completer<void>();
      final refresh = session.synchronizeNow();
      await relay.registrationEntered!.future;
      release.complete();
      HermesOutboxItem? settled;
      for (var n = 0; n < 300; n++) {
        settled = await db.select(db.hermesOutboxItems).getSingle();
        if (settled.state != HermesOutboxState.attempting) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      try {
        expect(
          settled!.firstAttemptAt,
          isNotNull,
          reason: 'the earlier HTTP dispatch may already have committed',
        );
        expect(settled.state, HermesOutboxState.backoff);
      } finally {
        relay.registrationRelease!.complete();
        await refresh;
      }
      now = now.add(const Duration(days: 28));
      await session.synchronizeNow();
      await session.waitForIdle();
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.needsReview,
      );
      expect(wire.calls, 1);
      expect(relay.textSent, isEmpty);
    },
  );

  test(
    'topology change at physical dispatch reclaims without backoff',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final adapter = HermesTransferHttpClientAdapter(
        delegate: _Adapter(),
        baseUri: Uri.parse('https://relay.example.test'),
      );
      relay.beforeTextDispatch = () async {
        relay.beforeTextDispatch = null;
        entered.complete();
        await release.future;
        await adapter.fetch(
          RequestOptions(
            path: 'https://relay.example.test/v1/relay/gateways/$_id/actions',
            method: 'POST',
            data: {'type': 'send_text'},
          ),
          null,
          null,
        );
      };
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'Synthetic topology race',
      );
      await entered.future;
      relay.registrationEntered = Completer<void>();
      relay.registrationRelease = Completer<void>();
      final refresh = session.synchronizeNow();
      await relay.registrationEntered!.future;
      release.complete();
      // The HTTP fence must reject while registration has paused readiness.
      await _until(() => relay.beforeTextDispatch == null);
      HermesOutboxItem? released;
      for (var n = 0; n < 300; n++) {
        released = await db.select(db.hermesOutboxItems).getSingle();
        if (released.state != HermesOutboxState.attempting) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      try {
        expect(released!.state, HermesOutboxState.queued);
        expect(released.retryCount, 0);
        expect(released.nextAttemptAt, isNull);
      } finally {
        relay.registrationRelease!.complete();
        await refresh;
      }
      await session.waitForIdle();
      expect(
        relay.textSent,
        hasLength(1),
        reason: 'the new topology must send now',
      );
      expect(relay.textSent.single.clientMessageId, queued.clientMessageId);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
    },
  );
}

Future<void> _until(bool Function() ready) async {
  for (var n = 0; n < 300; n++) {
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Synthetic network wait did not settle');
}

final class _Adapter implements HttpClientAdapter {
  int calls = 0;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    await requestStream?.drain<void>();
    return ResponseBody.fromString('{}', 200);
  }

  @override
  void close({bool force = false}) {}
}

final class _Vault implements HermesMediaVaultPort {
  @override
  Future<HermesMediaReadLease> openVerifiedRead(
    HermesMediaAssetVersion version,
  ) async => _Lease();
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected vault call');
}

final class _Lease implements HermesMediaReadLease {
  @override
  HermesMediaAssetVersion get version => _asset;
  @override
  int get size => 3;
  @override
  String get sha256 => _sha256OfBytes();
  @override
  Stream<List<int>> get plaintext => Stream.value([1, 2, 3]);
  @override
  Future<void> close() async {}
  @override
  void requestCancel() {}
  @override
  Future<void> get settled async {}
}

String _sha256OfBytes() => sha256.convert([1, 2, 3]).toString();

final class _ManualTimer implements Timer {
  _ManualTimer(this.delay, this.callback);
  final Duration delay;
  void Function()? callback;
  @override
  bool get isActive => callback != null;
  @override
  int get tick => 0;
  @override
  void cancel() => callback = null;
  void fire() {
    final work = callback;
    callback = null;
    work?.call();
  }
}
