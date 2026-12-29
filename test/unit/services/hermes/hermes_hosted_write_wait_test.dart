// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart'
    show ApplyInterceptor, QueryExecutor, QueryInterceptor, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_media.dart';
import 'package:unboundchat/services/hermes/hermes_relay_protocol.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/hermes_media_relay_fixture.dart';

const _id = mediaRelayFixtureId;
const _version = mediaVaultFixtureVersion;
final _hash = mediaVaultFixtureSha256;
String _channel(int n) => mediaRelayFixtureChannel(n);
const _limit = Duration(seconds: 120);
const _rateLimited = HermesRelayTransportException(
  HermesRelayTransportFailure.remoteRejected,
  statusCode: 429,
  code: HermesRelayErrorCode.rateLimited,
  retryAfter: _limit,
);
const _unavailable = HermesRelayTransportException(
  HermesRelayTransportFailure.remoteRejected,
  statusCode: 503,
);

/// Hosted writes after an explicit account `rate_limited` refusal.
void main() {
  late AppDatabase db;
  late _ClaimWrites claims;
  late DateTime clock;
  late Duration elapsed;
  late DriftHermesMessengerRepository repository;
  late MediaRelayFixture relay;
  late _ManualTimers timers;
  // One account lifetime, shared by every session the test starts.
  late HermesAccountAuthority authority;
  late HermesRelaySession session;

  Future<HermesRelaySession> startSession({
    List<Duration> retryDelays = const [Duration(minutes: 5)],
    int maxConcurrentOutboxCalls = 4,
  }) async {
    final started = HermesRelaySession(
      repository: repository,
      relay: relay,
      mediaVault: MediaVaultFixture(),
      acceptedCapabilities: {
        ...hermesRelaySupportedCapabilities,
        HermesRelayProtocolCapability.privateMedia,
      },
      identityGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('synthetic'),
        currentSupabaseUserId: () => 'synthetic',
      ),
      // The refused row's own 5-minute delay outlasts the 120-second limit,
      // so a send at expiry can only be the held sibling.
      outboxRetryDelays: retryDelays,
      maxConcurrentOutboxCalls: maxConcurrentOutboxCalls,
      now: () => clock,
      timerFactory: timers.call,
      accountAuthority: authority,
    );
    await started.start(localDeviceId: _id);
    return started;
  }

  setUp(() async {
    claims = _ClaimWrites();
    db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(claims));
    clock = DateTime.utc(2026, 12, 14, 12);
    elapsed = Duration.zero;
    repository = DriftHermesMessengerRepository(db, now: () => clock)
      ..setOutboxElapsedForTesting(() => elapsed);
    relay = MediaRelayFixture();
    timers = _ManualTimers();
    authority = HermesAccountAuthority(elapsed: () => elapsed);
    session = await startSession();
  });

  tearDown(() async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    await db.close();
  });

  void advance(Duration step) {
    clock = clock.add(step);
    elapsed += step;
  }

  Future<int> conversation(int channel) async => (await repository
      .findConversationId(gatewayId: _id, channelId: _channel(channel)))!;

  Future<HermesQueuedText> queueText(int channel, String text) async =>
      repository.queueText(
        conversationId: await conversation(channel),
        text: text,
      );

  Future<HermesQueuedText> queuePhoto(int channel) async {
    await db
        .into(db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: _version.assetId,
            generation: 1,
            direction: HermesMessageDirection.outbound,
            kind: HermesMediaKind.image,
            mimeType: 'image/jpeg',
            displayName: 'photo.jpg',
            plaintextSize: const Value(3),
            plaintextSha256: Value(_hash),
            localName: '${_version.assetId}.uhm',
            localCiphertextSize: const Value(163),
            localCiphertextSha256: Value('ab' * 32),
            envelopeVersion: const Value(1),
            keyVersion: const Value(1),
            state: HermesMediaAssetState.ready,
            createdAt: clock,
            updatedAt: clock,
          ),
        );
    return repository.queueMedia(
      conversationId: await conversation(channel),
      asset: _version,
      caption: 'Synthetic',
    );
  }

  Future<List<HermesOutboxItem>> rows() async =>
      (await db.select(db.hermesOutboxItems).get())
        ..sort((a, b) => a.id.compareTo(b.id));

  /// Sends a text on channel 0 that the relay refuses with [_rateLimited].
  Future<void> refuseFirstText() async {
    relay.textErrors.add(_rateLimited);
    await queueText(0, 'refused');
    await _until(() => relay.textSent.length == 1);
    await session.waitForIdle();
  }

  Future<void> expectRefusedRow(HermesOutboxItem refused) async {
    expect(refused.state, HermesOutboxState.backoff);
    expect(refused.reasonCode, HermesOutboxReasonCode.quota);
    expect(refused.retryCount, 1);
    expect(refused.attemptFence, 1);
    expect(
      refused.nextAttemptAt?.toUtc(),
      clock.add(const Duration(minutes: 5)),
    );
  }

  /// Holds the sibling through 119 s, then lets exactly it send at 120 s.
  Future<void> expectSiblingHeldThenSentOnce(
    HermesQueuedText sibling, {
    required int sentBefore,
    int fence = 0,
    int channel = 1,
  }) async {
    await session.synchronizeNow();
    await session.waitForIdle();
    advance(const Duration(seconds: 119));
    await session.synchronizeNow();
    await session.waitForIdle();
    expect(relay.textSent, hasLength(sentBefore));
    final held = (await rows()).last;
    expect(held.state, HermesOutboxState.queued);
    expect(held.retryCount, 0);
    expect(held.attemptFence, fence);
    expect(held.lastAttemptAt, isNull);

    // The wake is armed for exactly the remaining second, not a poll.
    final wake = timers.active
        .where((timer) => timer.delay == const Duration(seconds: 1))
        .single;
    advance(const Duration(seconds: 1));
    wake.fire();
    await _until(() => relay.textSent.length == sentBefore + 1);
    await session.waitForIdle();
    expect(relay.textSent.last.clientMessageId, sibling.clientMessageId);
    expect(relay.textSent.last.channelId, _channel(channel));
    expect(
      relay.textSent.where((a) => a.clientMessageId == sibling.clientMessageId),
      hasLength(1),
    );
    // The refused row keeps its own, later deadline.
    final remaining = await rows();
    expect(remaining, hasLength(1));
    expect(remaining.single.state, HermesOutboxState.backoff);
    expect(remaining.single.retryCount, 1);
  }

  test('a text rate limit holds another chat until Retry-After', () async {
    await refuseFirstText();
    await expectRefusedRow((await rows()).single);
    expect(timers.active.where((timer) => timer.delay == _limit), hasLength(1));

    final sibling = await queueText(1, 'held sibling');
    await expectSiblingHeldThenSentOnce(sibling, sentBefore: 1);
  });

  test('a text rate limit holds a same-chat text until Retry-After', () async {
    await refuseFirstText();
    await expectRefusedRow((await rows()).single);

    // The shared wait, not the refused row's own later deadline, holds it.
    final sibling = await queueText(0, 'held same-chat text');
    await expectSiblingHeldThenSentOnce(sibling, sentBefore: 1, channel: 0);
  });

  test('a ready photo send rate limit holds another chat', () async {
    relay.media.sendFailure = const HermesRelayMediaHttpFailure(
      429,
      code: HermesRelayErrorCode.rateLimited,
      retryAfter: _limit,
    );
    await queuePhoto(0);
    await _until(() => relay.media.uploads.length == 1);
    relay.media.release(0);
    await _until(
      () async => (await rows()).single.state == HermesOutboxState.backoff,
    );
    await session.waitForIdle();
    expect(relay.media.sent, isEmpty);
    await expectRefusedRow((await rows()).single);

    final sibling = await queueText(1, 'held sibling');
    await expectSiblingHeldThenSentOnce(sibling, sentBefore: 0);
  });

  test('a rate-limited photo upload holds another chat', () async {
    await queuePhoto(0);
    await _until(() => relay.media.uploads.length == 1);
    // The upload POST counts against the account write window too.
    relay.media.failUpload(
      0,
      const HermesRelayMediaHttpFailure(
        429,
        code: HermesRelayErrorCode.rateLimited,
        retryAfter: _limit,
      ),
    );
    await _until(
      () async => (await rows()).single.state == HermesOutboxState.backoff,
    );
    await session.waitForIdle();
    expect(relay.media.sent, isEmpty);
    await expectRefusedRow((await rows()).single);

    final sibling = await queueText(1, 'held sibling');
    await expectSiblingHeldThenSentOnce(sibling, sentBefore: 0);
  });

  test('a media quota on the upload stays a per-item retry', () async {
    await queuePhoto(0);
    await _until(() => relay.media.uploads.length == 1);
    relay.media.failUpload(
      0,
      const HermesRelayMediaHttpFailure(
        429,
        code: HermesRelayErrorCode.mediaQuotaExceeded,
        retryAfter: _limit,
      ),
    );
    await _until(
      () async => (await rows()).single.state == HermesOutboxState.backoff,
    );
    await session.waitForIdle();
    await queueText(1, 'not held');
    await _until(() => relay.textSent.length == 1);
    expect(relay.textSent.single.channelId, _channel(1));
  });

  test('a media quota on a photo lets same-chat text go first', () async {
    await queuePhoto(0);
    await _until(() => relay.media.uploads.length == 1);
    relay.media.failUpload(
      0,
      const HermesRelayMediaHttpFailure(
        429,
        code: HermesRelayErrorCode.mediaQuotaExceeded,
        retryAfter: Duration(seconds: 6),
      ),
    );
    await _until(
      () async => (await rows()).single.state == HermesOutboxState.backoff,
    );
    await session.waitForIdle();
    final photo = (await rows()).single;

    await queueText(0, 'not held');
    await _until(() => relay.textSent.length == 1);
    await session.waitForIdle();
    expect(relay.textSent.single.channelId, _channel(0));
    expect(relay.media.sent, isEmpty);
    // The refused photo keeps its own deadline and fence.
    expect((await rows()).single, photo);
  });

  test('a recreated session of the same account keeps the wait', () async {
    await refuseFirstText();
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    final sibling = await queueText(1, 'held across restart');
    session = await startSession();
    await expectSiblingHeldThenSentOnce(sibling, sentBefore: 1);
  });

  test('a wall clock set back does not lengthen the wait', () async {
    await refuseFirstText();
    // Only the wall clock moves; the wait follows elapsed time.
    clock = clock.subtract(const Duration(hours: 1));
    final sibling = await queueText(1, 'held sibling');
    await expectSiblingHeldThenSentOnce(sibling, sentBefore: 1);
  });

  test('another account lifetime never inherits the wait', () async {
    await refuseFirstText();
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    authority = HermesAccountAuthority(elapsed: () => elapsed);
    session = await startSession();
    await queueText(1, 'not held');
    await _until(() => relay.textSent.length == 2);
    expect(relay.textSent.last.channelId, _channel(1));
  });

  test('an in-flight send refused later extends the wait', () async {
    final dispatches = <Completer<void>>[];
    relay.beforeTextDispatch = () {
      final dispatch = Completer<void>();
      dispatches.add(dispatch);
      return dispatch.future;
    };
    relay.textErrors.addAll([_rateLimited, _rateLimited]);
    await queueText(0, 'refused first');
    await queueText(1, 'already in flight');
    await _until(() => dispatches.length == 2);
    relay.beforeTextDispatch = null;
    dispatches[0].complete();
    await _until(() => relay.textSent.length == 1);
    await _until(() async => (await rows()).first.retryCount == 1);
    advance(const Duration(seconds: 60));
    dispatches[1].complete();
    await _until(() => relay.textSent.length == 2);
    await session.waitForIdle();

    final sibling = await queueText(2, 'held sibling');
    await session.synchronizeNow();
    await session.waitForIdle();
    // The first deadline has passed; the in-flight refusal's has not.
    advance(const Duration(seconds: 61));
    await session.synchronizeNow();
    await session.waitForIdle();
    expect(relay.textSent, hasLength(2));
    expect((await rows()).last.attemptFence, 0);
    advance(const Duration(seconds: 59));
    timers.active
        .where((timer) => timer.delay == const Duration(seconds: 59))
        .single
        .fire();
    await _until(() => relay.textSent.length == 3);
    await session.waitForIdle();
    expect(relay.textSent.last.clientMessageId, sibling.clientMessageId);
  });

  test('a refusal during a sibling claim releases that claim', () async {
    final entered = Completer<void>();
    final refusal = Completer<void>();
    relay.beforeTextDispatch = () {
      entered.complete();
      return refusal.future;
    };
    relay.textErrors.add(_rateLimited);
    await queueText(0, 'refused');
    await entered.future;
    relay.beforeTextDispatch = null;
    // The refusal lands after the sibling's claim is written, inside that
    // claim's transaction, so only the check after the claim can see it.
    claims.afterAttemptWrite = () async {
      refusal.complete();
      await _until(() => authority.hostedWriteWaitRemaining > Duration.zero);
    };
    final sibling = await queueText(1, 'claimed, then released');
    await _until(() async => (await rows()).last.attemptFence == 2);
    await session.waitForIdle();
    expect(claims.afterAttemptWrite, isNull);
    expect(relay.textSent, hasLength(1));
    await expectRefusedRow((await rows()).first);
    // Claimed and released: the claim is fenced off, its accounting undone.
    final released = (await rows()).last;
    expect(released.state, HermesOutboxState.queued);
    expect(released.retryCount, 0);
    expect(released.firstAttemptAt, isNull);
    expect(released.lastAttemptAt, isNull);

    await expectSiblingHeldThenSentOnce(sibling, sentBefore: 1, fence: 2);
  });

  test('a cancelled held message never reaches the relay', () async {
    await refuseFirstText();
    final sibling = await queueText(1, 'cancel me');
    await session.synchronizeNow();
    await session.waitForIdle();
    await repository.cancelMessage(sibling.localMessageId);
    advance(_limit);
    timers.active.where((timer) => timer.delay == _limit).single.fire();
    await session.waitForIdle();
    expect(relay.textSent, hasLength(1));
    expect(
      relay.textSent.where((a) => a.clientMessageId == sibling.clientMessageId),
      isEmpty,
    );
  });

  test('a due held retry reports the account write limit', () async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    session = await startSession(retryDelays: const [Duration(seconds: 1)]);
    repository.historyDiagnostics = (event, {required fields}) =>
        AppLogger.instance.event(event, fields: fields);
    final held = <Map<String, Object?>?>[];
    AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
      if (name == 'sync.hermes_outbox_held.observed') held.add(data);
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    relay.textErrors.add(
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 500,
      ),
    );
    await queueText(1, 'PRIVATE_SENTINEL');
    await _until(() => relay.textSent.length == 1);
    await session.waitForIdle();
    relay.textErrors.add(_rateLimited);
    await queueText(0, 'refused');
    await _until(() => relay.textSent.length == 2);
    await session.waitForIdle();

    advance(const Duration(seconds: 1));
    await session.synchronizeNow();
    await session.waitForIdle();
    await _until(() => held.isNotEmpty);
    expect(relay.textSent, hasLength(2));
    expect(held.map((fields) => fields?['gate']), ['account_write_limit']);
    expect(held.toString(), isNot(contains('PRIVATE_SENTINEL')));
  });

  for (final entry in <(String, HermesRelayTransportException)>[
    (
      'rate_limited without Retry-After',
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 429,
        code: HermesRelayErrorCode.rateLimited,
      ),
    ),
    (
      'an unknown 429',
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 429,
        retryAfter: _limit,
      ),
    ),
    (
      'a full mailbox',
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 429,
        code: HermesRelayErrorCode.inboundQueueQuotaExceeded,
        retryAfter: _limit,
      ),
    ),
    (
      'a generic quota',
      const HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 409,
        code: HermesRelayErrorCode.channelQuotaExceeded,
        retryAfter: _limit,
      ),
    ),
  ]) {
    test('${entry.$1} stays a per-item retry', () async {
      relay.textErrors.add(entry.$2);
      await queueText(0, 'refused');
      await _until(() => relay.textSent.length == 1);
      await session.waitForIdle();
      expect((await rows()).single.state, HermesOutboxState.backoff);
      await queueText(1, 'not held');
      await _until(() => relay.textSent.length == 2);
      expect(relay.textSent.last.channelId, _channel(1));
    });
  }

  test('a rate-limited media context read is not a write limit', () async {
    relay.media.contextFailure = const HermesRelayMediaHttpFailure(
      429,
      code: HermesRelayErrorCode.rateLimited,
      retryAfter: _limit,
    );
    await queuePhoto(0);
    await _until(() => relay.media.contextCalls == 1);
    await session.waitForIdle();
    await queueText(1, 'not held');
    await _until(() => relay.textSent.length == 1);
    expect(relay.textSent.single.channelId, _channel(1));
  });

  test('local send capacity alone sets no account wait', () async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    session = await startSession(maxConcurrentOutboxCalls: 1);
    final entered = Completer<void>();
    final release = Completer<void>();
    relay.beforeTextDispatch = () {
      entered.complete();
      return release.future;
    };
    await queueText(0, 'occupies the only slot');
    await entered.future;
    final second = await queueText(1, 'waits for the slot');
    await _until(() async => (await rows()).length == 2);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect((await rows()).last.attemptFence, 0);
    relay.beforeTextDispatch = null;
    release.complete();
    await _until(() => relay.textSent.length == 2);
    expect(relay.textSent.last.clientMessageId, second.clientMessageId);
    expect(authority.hostedWriteWaitRemaining, Duration.zero);
  });

  Future<MessageStatus> statusOf(HermesQueuedText text) async =>
      (await (db.select(db.messages)
                ..where((table) => table.id.equals(text.localMessageId)))
              .getSingle())
          .status;

  test('a follower refused behind a held send holds both chats', () async {
    final release = Completer<void>();
    relay.beforeTextDispatch = () {
      relay.beforeTextDispatch = null;
      return release.future;
    };
    final a = await queueText(0, 'held A');
    await _until(() => relay.textEntered.length == 1);
    relay.textErrors.add(_rateLimited);
    await queueText(0, 'refused follower B');
    await _until(() => relay.textSent.length == 1);
    await _until(() async => (await rows())[1].retryCount == 1);
    final c = await queueText(0, 'same-chat C');
    final d = await queueText(1, 'other-chat D');
    advance(const Duration(seconds: 119));
    await session.synchronizeNow();
    // The pass at 119 s held for the remaining second instead of sending.
    await _until(
      () => timers.active.any((t) => t.delay == const Duration(seconds: 1)),
    );
    expect(relay.textEntered, hasLength(2));
    for (final row in (await rows()).skip(2)) {
      expect(row.state, HermesOutboxState.queued);
      expect(row.attemptFence, 0);
      expect(row.retryCount, 0);
    }

    advance(const Duration(seconds: 1));
    timers.active
        .where((timer) => timer.delay == const Duration(seconds: 1))
        .single
        .fire();
    await _until(() => relay.textEntered.length == 4);
    release.complete();
    await session.waitForIdle();
    for (final text in [a, c, d]) {
      expect(
        relay.textEntered.where(
          (t) => t.clientMessageId == text.clientMessageId,
        ),
        hasLength(1),
      );
      expect(await statusOf(text), MessageStatus.sent);
    }
    expect((await rows()).single.reasonCode, HermesOutboxReasonCode.quota);
  });

  /// Cancels and retries text A while its first call is live, and lets the
  /// pump run a pass after the retry.
  Future<void> withdrawAndRetry(HermesQueuedText a, int fence) async {
    await repository.cancelMessage(a.localMessageId);
    await repository.retryMessage(a.localMessageId);
    await session.synchronizeNow();
    // The retry waits unclaimed for A's live call: no attempt is charged.
    final row = (await rows()).single;
    expect(row.state, HermesOutboxState.queued);
    expect(row.attemptFence, fence);
    expect(row.retryCount, 1);
    expect(relay.textEntered, hasLength(1));
  }

  /// Holds text A's first call, cancels and retries A, and lets the pump
  /// see the retry while that call is still live.
  Future<(HermesQueuedText, Completer<void>)> holdRetriedText() async {
    final release = Completer<void>();
    relay.beforeTextDispatch = () {
      relay.beforeTextDispatch = null;
      return release.future;
    };
    final a = await queueText(0, 'held, cancelled and retried');
    await _until(() => relay.textEntered.length == 1);
    // Claim 1, cancel 2, retry 3: one live call for A.
    await withdrawAndRetry(a, 3);
    return (a, release);
  }

  test('a retry withdrawn during its row call is never sent', () async {
    final (a, release) = await holdRetriedText();
    await repository.cancelMessage(a.localMessageId);
    final cancelled = (await rows()).single;
    expect(cancelled.state, HermesOutboxState.cancelled);
    expect(cancelled.attemptFence, 4);

    relay.textErrors.add(_unavailable);
    release.complete();
    await _until(() => relay.textSent.isNotEmpty);
    await session.waitForIdle();
    await session.synchronizeNow();
    await session.waitForIdle();
    expect(relay.textEntered.single.clientMessageId, a.clientMessageId);
    final row = (await rows()).single;
    expect(row.state, HermesOutboxState.cancelled);
    expect(row.attemptFence, 4);
    final binding = await (db.select(
      db.hermesMessageBindings,
    )..where((table) => table.id.equals(row.messageBindingId))).getSingle();
    expect(binding.relayMessageId, isNull);
    expect(await statusOf(a), MessageStatus.cancelled);
  });

  test('a retry waiting for its row call keeps the account wait', () async {
    final (a, release) = await holdRetriedText();
    relay.textErrors.add(_rateLimited);
    await queueText(1, 'refused in another chat');
    await _until(() => relay.textSent.length == 1);
    await _until(() async => (await rows()).last.retryCount == 1);
    expect(authority.hostedWriteWaitRemaining, _limit);

    relay.textErrors.add(_unavailable);
    release.complete();
    await _until(() => relay.textSent.length >= 2);
    await session.waitForIdle();
    advance(const Duration(seconds: 119));
    await session.synchronizeNow();
    await session.waitForIdle();
    expect(relay.textEntered, hasLength(2));
    final waiting = (await rows()).first;
    expect(waiting.state, HermesOutboxState.queued);
    expect(waiting.attemptFence, 3);

    advance(const Duration(seconds: 1));
    timers.active
        .where((timer) => timer.delay == const Duration(seconds: 1))
        .single
        .fire();
    await _until(() => relay.textEntered.length == 3);
    await session.waitForIdle();
    expect(relay.textEntered.map((action) => action.clientMessageId), [
      a.clientMessageId,
      isNot(a.clientMessageId),
      a.clientMessageId,
    ]);
    expect(await statusOf(a), MessageStatus.sent);
    // Only the refused row of the other chat remains, on its own deadline.
    final refused = (await rows()).single;
    expect(refused.state, HermesOutboxState.backoff);
    expect(refused.reasonCode, HermesOutboxReasonCode.quota);
  });

  for (final accepted in [true, false]) {
    test(
      'a retry waiting for its row call after '
      '${accepted ? 'a receipt is not sent again' : 'a 503 is sent once'}',
      () async {
        final (a, release) = await holdRetriedText();
        if (!accepted) relay.textErrors.add(_unavailable);
        release.complete();
        await _until(() => relay.textSent.isNotEmpty);
        await session.waitForIdle();
        await session.synchronizeNow();
        await session.waitForIdle();
        // A second call can only start after the first one has settled.
        expect(relay.textEntered.map((action) => action.clientMessageId), [
          for (var n = 0; n < (accepted ? 1 : 2); n++) a.clientMessageId,
        ]);
        expect(relay.textSent, hasLength(relay.textEntered.length));
        expect(await statusOf(a), MessageStatus.sent);
        expect(await rows(), isEmpty);
      },
    );
  }

  test('retries waiting for a held row call take no call slot', () async {
    await session.dispose(cause: HermesSocketRetireCause.lifecycle);
    session = await startSession(maxConcurrentOutboxCalls: 2);
    final released = <Object?>[];
    AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
      if (name.startsWith('sync.hermes_outbox.') &&
          data?['outcome'] == 'released') {
        released.add(data?['reason']);
      }
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    final (a, release) = await holdRetriedText();
    // A second cancel and retry: cancel 4, retry 5.
    await withdrawAndRetry(a, 5);

    // Two waiting retries of A leave the second slot to another chat.
    final b = await queueText(1, 'other chat while A is held');
    await _until(() => relay.textEntered.length == 2);
    expect(relay.textEntered.last.clientMessageId, b.clientMessageId);

    release.complete();
    await session.waitForIdle();
    await session.synchronizeNow();
    await session.waitForIdle();
    expect(
      relay.textEntered.where((t) => t.clientMessageId == a.clientMessageId),
      hasLength(1),
    );
    // The waiting retries were never claimed, so none is released.
    expect(released.where((reason) => reason == 'row_call_settled'), isEmpty);
    expect(await statusOf(a), MessageStatus.sent);
    expect(await statusOf(b), MessageStatus.sent);
    expect(await rows(), isEmpty);
  });

  for (final withdrawn in [0, 1, 3]) {
    test(
      '$withdrawn withdrawn retries of a held text cost no attempt',
      () async {
        // The production retry schedule, stated explicitly.
        const schedule = [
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
        await session.dispose(cause: HermesSocketRetireCause.lifecycle);
        session = await startSession(retryDelays: schedule);
        final release = Completer<void>();
        relay.beforeTextDispatch = () {
          relay.beforeTextDispatch = null;
          return release.future;
        };
        final a = await queueText(0, 'held A');
        await _until(() => relay.textEntered.length == 1);
        for (var n = 0; n < withdrawn; n++) {
          await repository.cancelMessage(a.localMessageId);
          await repository.retryMessage(a.localMessageId);
          // A pass that started after this retry has finished.
          await session.synchronizeNow();
          expect(relay.textEntered, hasLength(1));
        }
        await repository.cancelMessage(a.localMessageId);
        relay.textErrors.add(_unavailable);
        release.complete();
        await _until(() => relay.textSent.isNotEmpty);
        await session.waitForIdle();
        expect((await rows()).single.state, HermesOutboxState.cancelled);

        relay.textErrors.add(_unavailable);
        await repository.retryMessage(a.localMessageId);
        await _until(() => relay.textSent.length == 2);
        await session.waitForIdle();
        expect(relay.textEntered, hasLength(2));
        final row = (await rows()).single;
        expect(row.state, HermesOutboxState.backoff);
        expect(row.retryCount, 2);

        advance(schedule[1] - const Duration(seconds: 1));
        await session.synchronizeNow();
        await session.waitForIdle();
        expect(relay.textEntered, hasLength(2));
        advance(const Duration(seconds: 1));
        await session.synchronizeNow();
        await _until(() => relay.textEntered.length == 3);
        await session.waitForIdle();
        expect(
          relay.textEntered.map((action) => action.clientMessageId),
          List.filled(3, a.clientMessageId),
        );
        expect(await statusOf(a), MessageStatus.sent);
      },
    );
  }
}

Future<void> _until(FutureOr<bool> Function() condition) async {
  for (var n = 0; n < 500; n++) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Hosted write wait did not reach the expected state');
}

/// Runs [afterAttemptWrite] once, inside the claim's transaction, right after
/// the next outbox row is written as attempting.
final class _ClaimWrites extends QueryInterceptor {
  Future<void> Function()? afterAttemptWrite;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await executor.runUpdate(statement, args);
    final hook = afterAttemptWrite;
    if (hook != null &&
        statement.startsWith('UPDATE "hermes_outbox_items"') &&
        args.contains(HermesOutboxState.attempting.name)) {
      afterAttemptWrite = null;
      await hook();
    }
    return result;
  }
}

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
