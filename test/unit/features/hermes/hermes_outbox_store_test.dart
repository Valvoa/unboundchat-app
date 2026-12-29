// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/store/hermes_media_store.dart';
import 'package:unboundchat/features/hermes/store/hermes_outbox_store.dart';
import 'package:unboundchat/features/hermes/store/hermes_store_context.dart';
import 'package:unboundchat/features/hermes/store/src/hermes_media_store_hooks.dart';

import '../../../helpers/test_database.dart';

Never _unexpected() => throw StateError('unexpected cross-store operation');

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late HermesOutboxStore store;
  late HermesOutboxStore Function() reopenStore;
  late HermesStoreContext context;
  late int conversationId;
  late int messageId;
  var now = DateTime.utc(2026, 9, 6, 12);
  var elapsed = Duration.zero;
  var deletionPending = false;
  var sequence = 0;

  setUp(() async {
    now = DateTime.utc(2026, 9, 6, 12);
    elapsed = Duration.zero;
    deletionPending = false;
    sequence = 0;
    db = createTestDatabase();
    repository = DriftHermesMessengerRepository(db, now: () => now);
    context = HermesStoreContext(db, now: () => now);
    final media = HermesMediaStore(
      context,
      HermesMediaStoreHooks(
        requireRecoveryFence: (_) => _unexpected(),
        requireRecoveryReady: (_) => _unexpected(),
        validateId: (_) => _unexpected(),
        validateRecoveryCursor: (_, {positive = false}) => _unexpected(),
        confirmExactAcknowledgement: (_, {required acknowledgedCursor}) =>
            _unexpected(),
        applyConversationDescriptor: (_, _) => _unexpected(),
        outboxForLocalMessage: (_) => _unexpected(),
        requireQueueableOutboxAction: (_) => _unexpected(),
        queueLocalMessage:
            ({required conversationId, required text, stableClientMessageId}) =>
                _unexpected(),
        validateText: (_) => _unexpected(),
        validateCanonicalUuid: (_) => _unexpected(),
        e2eGatewayIds: () => context.e2eGateways.ids,
        finishOutboxAttempt: (_, _) => _unexpected(),
        releaseUnsentOutboxAttempt: (_) => _unexpected(),
        markOutboxItemAccepted:
            ({
              required gatewayId,
              required channelId,
              required clientMessageId,
              required relayMessageId,
              required eventId,
              required sequence,
            }) => _unexpected(),
      ),
    );
    reopenStore = () => HermesOutboxStore(
      context,
      HermesOutboxStoreHooks(
        validateId: (id) => expect(id, isNotEmpty),
        mediaStore: () => media,
        interactiveStore: () => _unexpected(),
        topologyStore: () => _unexpected(),
        catchingUpGateways: () => {},
        catchUpChanges: () => _unexpected(),
        conversationSendBlocked: (_) async => deletionPending,
        requireConversationSendAllowed: (_) => _unexpected(),
        loadGatewayDeliverySnapshot: repository.loadGatewayDeliverySnapshot,
        loadConversationAddress: repository.loadConversationAddress,
        markOutboxItemAccepted: repository.markOutboxItemAccepted,
        historyDiagnostics: () => null,
      ),
    );
    store = reopenStore()..setOutboxElapsedForTesting(() => elapsed);
    await repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: 'device-1',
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
    conversationId = (await repository.findConversationId(
      gatewayId: 'gateway-1',
      channelId: 'channel-1',
    ))!;
    messageId = (await repository.queueText(
      conversationId: conversationId,
      text: 'synthetic outbox text',
    )).localMessageId;
  });
  tearDown(() => db.close());

  Future<HermesOutboxClaimBatch> claim({
    int maxAttempts = 4,
    Set<String> excludedChannelIds = const {},
  }) => store.claimEligibleOutboxAttempts(
    'gateway-1',
    maxAttempts: maxAttempts,
    excludedChannelIds: excludedChannelIds,
  );

  void advance(Duration step) {
    now = now.add(step);
    elapsed += step;
  }

  Future<HermesOutboxItem> outboxRow(int localMessageId) async {
    final binding = await (db.select(
      db.hermesMessageBindings,
    )..where((t) => t.localMessageId.equals(localMessageId))).getSingle();
    return (db.select(
      db.hermesOutboxItems,
    )..where((t) => t.messageBindingId.equals(binding.id))).getSingle();
  }

  Future<int> queueText(String text, {int? conversation}) async =>
      (await repository.queueText(
        conversationId: conversation ?? conversationId,
        text: text,
      )).localMessageId;

  Future<int> queuePhoto() async {
    const asset = HermesMediaAssetVersion(
      '33333333-3333-4333-8333-333333333333',
      1,
    );
    await db
        .into(db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: asset.assetId,
            generation: asset.generation,
            direction: HermesMessageDirection.outbound,
            kind: HermesMediaKind.image,
            mimeType: 'image/jpeg',
            displayName: 'synthetic.jpg',
            plaintextSize: const Value(3),
            plaintextSha256: Value('01' * 32),
            localName: '${asset.assetId}.uhm',
            localCiphertextSize: const Value(163),
            localCiphertextSha256: Value('ab' * 32),
            envelopeVersion: const Value(1),
            keyVersion: const Value(1),
            state: HermesMediaAssetState.ready,
            createdAt: now,
            updatedAt: now,
          ),
        );
    return (await repository.queueMedia(
      conversationId: conversationId,
      asset: asset,
    )).localMessageId;
  }

  Future<void> accept(HermesOutboxAttemptFence attempt) async {
    sequence++;
    expect(
      await store.finishOutboxAttempt(
        attempt,
        HermesOutboxOutcome.accepted(
          HermesOutboxAcceptance(
            relayMessageId: 'relay-$sequence',
            eventId: 'event-$sequence',
            sequence: sequence,
          ),
        ),
      ),
      isTrue,
    );
  }

  /// Puts a row into an attempted backoff that waits until [until].
  Future<HermesOutboxItem> waitUntil(
    int localMessageId,
    DateTime until,
    HermesOutboxReasonCode reason,
  ) async {
    final row = await outboxRow(localMessageId);
    await (db.update(
      db.hermesOutboxItems,
    )..where((t) => t.id.equals(row.id))).write(
      HermesOutboxItemsCompanion(
        state: const Value(HermesOutboxState.backoff),
        attemptFence: const Value(1),
        retryCount: const Value(1),
        firstAttemptAt: Value(now),
        lastAttemptAt: Value(now),
        nextAttemptAt: Value(until),
        reasonCode: Value(reason),
      ),
    );
    return outboxRow(localMessageId);
  }

  Future<int> secondConversation() async {
    await repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: 'device-1',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'gateway-1',
            channels: [
              HermesTopologyChannel(
                channelId: 'channel-1',
                displayName: 'Helper',
                archived: false,
              ),
              HermesTopologyChannel(
                channelId: 'channel-2',
                displayName: 'Second helper',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
    return (await repository.findConversationId(
      gatewayId: 'gateway-1',
      channelId: 'channel-2',
    ))!;
  }

  test(
    'a deferred row lets later text and media go and wakes once at its deadline',
    () async {
      final first = (await claim()).attempts.single;
      final deadline = now.add(const Duration(minutes: 10));
      expect(
        await store.finishOutboxAttempt(
          first,
          HermesOutboxOutcome.temporary(
            reasonCode: HermesOutboxReasonCode.quota,
            retryAt: deadline,
          ),
        ),
        isTrue,
      );
      final deferred = await outboxRow(messageId);
      final text = await queueText('synthetic later text');
      final photo = await queuePhoto();

      // A claim owns only its row: two passes each take one distinct row of
      // the chat, in outbox order, and never the same row twice.
      final batches = await Future.wait([claim(), claim()]);
      expect(batches.map((batch) => batch.attempts.single.localMessageId), [
        text,
        photo,
      ]);
      final textClaim = batches.first.attempts.single;
      expect(
        batches.map((batch) => batch.nextWakeAt?.toUtc()),
        contains(deadline.toUtc()),
      );
      expect(await outboxRow(messageId), deferred);
      expect(
        await store.releaseUnsentOutboxAttempt(batches.last.attempts.single),
        isTrue,
      );
      await accept(textClaim);
      // A late receipt for the settled text changes nothing.
      expect(
        await store.finishOutboxAttempt(
          textClaim,
          HermesOutboxOutcome.temporary(
            reasonCode: HermesOutboxReasonCode.timedOut,
            retryAt: now,
          ),
        ),
        isFalse,
      );

      // A restart keeps the deferred row's deadline and lets the photo go.
      store = reopenStore();
      await store.recoverInterruptedOutbox();
      final photoClaim = await claim();
      expect(photoClaim.attempts.single.localMessageId, photo);
      expect(photoClaim.nextWakeAt?.toUtc(), deadline.toUtc());
      expect(await outboxRow(messageId), deferred);
      expect(
        await store.releaseUnsentOutboxAttempt(photoClaim.attempts.single),
        isTrue,
      );
      final photoAgain = (await claim()).attempts.single;
      expect(photoAgain.localMessageId, photo);
      await accept(photoAgain);

      final idle = await claim();
      expect(idle.attempts, isEmpty);
      expect(idle.nextWakeAt?.toUtc(), deadline.toUtc());
      advance(const Duration(minutes: 10) - const Duration(seconds: 1));
      expect((await claim()).attempts, isEmpty);
      expect(await outboxRow(messageId), deferred);

      advance(const Duration(seconds: 1));
      final woken = (await claim()).attempts.single;
      expect(woken.outboxId, first.outboxId);
      expect(woken.attemptFence, first.attemptFence + 1);
      expect((await claim()).attempts, isEmpty);
    },
  );

  test('one slot goes to the oldest ready row of any channel', () async {
    final second = await secondConversation();
    final review = await outboxRow(messageId);
    await (db.update(
      db.hermesOutboxItems,
    )..where((t) => t.id.equals(review.id))).write(
      HermesOutboxItemsCompanion(
        state: const Value(HermesOutboxState.needsReview),
        reasonCode: const Value(HermesOutboxReasonCode.legacyAttemptUnknown),
        firstAttemptAt: Value(now),
      ),
    );
    final b1 = await queueText('synthetic b1', conversation: second);
    final a2 = await queueText('synthetic a2');
    final order = <int>[];
    Future<void> sendOne() async {
      final attempt = (await claim(maxAttempts: 1)).attempts.single;
      order.add(attempt.localMessageId);
      await accept(attempt);
    }

    await sendOne();
    final b2 = await queueText('synthetic b2', conversation: second);
    await sendOne();
    final a3 = await queueText('synthetic a3');
    await sendOne();
    await sendOne();
    expect(order, [b1, a2, b2, a3]);
    expect((await claim()).attempts, isEmpty);
    expect((await outboxRow(messageId)).state, HermesOutboxState.needsReview);
  });

  for (final retainedFirst in [true, false]) {
    test(
      'reply recovery claims only its row and fence (retained row ${retainedFirst ? 'first' : 'second'})',
      () async {
        final other = await queueText('synthetic sibling');
        final retainedId = retainedFirst ? messageId : other;
        final siblingId = retainedFirst ? other : messageId;
        final deadline = now.add(const Duration(minutes: 10));
        final retained = await waitUntil(
          retainedId,
          deadline,
          HermesOutboxReasonCode.quota,
        );
        final sibling = await waitUntil(
          siblingId,
          now,
          HermesOutboxReasonCode.mailboxFull,
        );
        HermesOutboxAttemptFence fence(int attemptFence) =>
            HermesOutboxAttemptFence(
              outboxId: retained.id,
              attemptFence: attemptFence,
              gatewayId: 'gateway-1',
              channelId: 'channel-1',
              localMessageId: retainedId,
              clientMessageId: 'synthetic-client',
              text: 'synthetic',
              retryCount: 1,
              firstAttemptAt: now,
            );
        Future<HermesOutboxClaimBatch> recover(int attemptFence) => runZoned(
          () => claim(maxAttempts: 1),
          zoneValues: {#hermesOutboxReplyRecovery: fence(attemptFence)},
        );

        // The retained row still waits; the due sibling is not touched.
        expect((await recover(1)).attempts, isEmpty);
        expect(await outboxRow(siblingId), sibling);
        expect(await outboxRow(retainedId), retained);

        advance(const Duration(minutes: 10));
        expect((await recover(0)).attempts, isEmpty, reason: 'stale fence');
        expect(await outboxRow(siblingId), sibling);
        expect(await outboxRow(retainedId), retained);

        final claimed = (await recover(1)).attempts.single;
        expect(claimed.outboxId, retained.id);
        expect(claimed.attemptFence, 2);
        final kept = await outboxRow(siblingId);
        expect(kept, sibling);
        expect(kept.state, HermesOutboxState.backoff);
        expect(kept.reasonCode, HermesOutboxReasonCode.mailboxFull);
        expect(kept.attemptFence, 1);
        expect(kept.nextAttemptAt, sibling.nextAttemptAt);
      },
    );
  }

  final ownHolds = <String, Future<void> Function(HermesOutboxItem)>{
    'review': (row) async {
      await (db.update(
        db.hermesOutboxItems,
      )..where((t) => t.id.equals(row.id))).write(
        HermesOutboxItemsCompanion(
          state: const Value(HermesOutboxState.needsReview),
          reasonCode: const Value(HermesOutboxReasonCode.legacyAttemptUnknown),
          firstAttemptAt: Value(now),
        ),
      );
    },
    'media cancellation': (row) async {
      const asset = '44444444-4444-4444-8444-444444444444';
      await db
          .into(db.hermesMediaAssets)
          .insert(
            HermesMediaAssetsCompanion.insert(
              assetId: asset,
              generation: 1,
              direction: HermesMessageDirection.outbound,
              kind: HermesMediaKind.image,
              mimeType: 'image/png',
              displayName: 'synthetic.png',
              localName: '$asset.uhm',
              state: HermesMediaAssetState.staging,
              createdAt: now,
              updatedAt: now,
            ),
          );
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      await db
          .into(db.hermesMessageMedia)
          .insert(
            HermesMessageMediaCompanion.insert(
              messageBindingId: Value(row.messageBindingId),
              assetId: asset,
              assetGeneration: 1,
              mediaActionId: const Value(
                '55555555-5555-4555-8555-555555555555',
              ),
              channelBindingId: channel.id,
              role: HermesMediaLinkRole.upload,
              direction: HermesMessageDirection.outbound,
              transferState: HermesMediaTransferState.pending,
              cancelState: HermesMediaCancelState.requested,
              createdAt: now,
              updatedAt: now,
            ),
          );
    },
    'expired retry window': (row) async {
      await (db.update(
        db.hermesOutboxItems,
      )..where((t) => t.id.equals(row.id))).write(
        HermesOutboxItemsCompanion(
          state: const Value(HermesOutboxState.backoff),
          retryCount: const Value(1),
          firstAttemptAt: Value(now.subtract(const Duration(days: 29))),
          lastAttemptAt: Value(now.subtract(const Duration(days: 29))),
          nextAttemptAt: Value(now),
          reasonCode: const Value(HermesOutboxReasonCode.timedOut),
        ),
      );
    },
    'missing client id': (row) async {
      await (db.update(
        db.hermesMessageBindings,
      )..where((t) => t.id.equals(row.messageBindingId))).write(
        const HermesMessageBindingsCompanion(clientMessageId: Value(null)),
      );
    },
  };
  for (final entry in ownHolds.entries) {
    test('a row held by its own ${entry.key} lets later text go', () async {
      final held = await outboxRow(messageId);
      await entry.value(held);
      final later = await queueText('synthetic later text');
      final before = await outboxRow(messageId);

      final batch = await claim();
      expect(batch.attempts.single.localMessageId, later);
      final after = await outboxRow(messageId);
      if (entry.key == 'expired retry window') {
        expect(after.state, HermesOutboxState.needsReview);
        expect(after.retryCount, before.retryCount);
      } else {
        expect(after, before);
      }
      expect((await claim()).attempts, isEmpty);
    });
  }

  final sharedHolds = <String, Future<void> Function()>{
    'an excluded channel': () async {},
    'an unavailable channel': () async {
      await db
          .update(db.hermesChannelBindings)
          .write(
            const HermesChannelBindingsCompanion(
              availability: Value(HermesChannelAvailability.missing),
            ),
          );
    },
    'an unavailable gateway': () async {
      await db
          .update(db.hermesGatewayAccounts)
          .write(
            const HermesGatewayAccountsCompanion(
              availability: Value(HermesGatewayAvailability.unavailable),
            ),
          );
    },
    'a pending conversation deletion': () async => deletionPending = true,
  };
  for (final entry in sharedHolds.entries) {
    test('${entry.key} still holds every row past a deferred one', () async {
      await waitUntil(
        messageId,
        now.add(const Duration(minutes: 10)),
        HermesOutboxReasonCode.quota,
      );
      final later = await queueText('synthetic later text');
      await entry.value();
      final before = await db.select(db.hermesOutboxItems).get();

      final batch = await claim(
        excludedChannelIds: entry.key == 'an excluded channel'
            ? {'channel-1'}
            : const {},
      );
      expect(batch.attempts, isEmpty);
      expect(await db.select(db.hermesOutboxItems).get(), before);
      expect((await outboxRow(later)).state, HermesOutboxState.queued);
    });
  }

  test('two claims serialize and release invalidates the old fence', () async {
    final batches = await Future.wait([claim(), claim()]);
    expect(
      batches.map((batch) => batch.attempts.length),
      unorderedEquals([1, 0]),
    );
    final first = batches.expand((batch) => batch.attempts).single;
    expect(await store.releaseUnsentOutboxAttempt(first), isTrue);
    final released = await db.select(db.hermesOutboxItems).getSingle();
    expect(released.state, HermesOutboxState.queued);
    expect(released.retryCount, 0);
    expect(released.firstAttemptAt, isNull);
    final second = (await claim()).attempts.single;
    expect(second.outboxId, first.outboxId);
    expect(second.clientMessageId, first.clientMessageId);
    expect(second.attemptFence, greaterThan(first.attemptFence));
    expect(await store.releaseUnsentOutboxAttempt(first), isFalse);
    expect(
      await store.finishOutboxAttempt(
        first,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.timedOut,
          retryAt: now,
        ),
      ),
      isFalse,
    );
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).attemptFence,
      second.attemptFence,
    );
    expect(await store.releaseUnsentOutboxAttempt(second), isTrue);
  });

  test(
    'crash after claim before send fences the interrupted callback',
    () async {
      final first = (await claim()).attempts.single;
      // No transport call occurs between this claim and startup recovery.
      store = reopenStore();
      await store.recoverInterruptedOutbox();
      final recovered = await db.select(db.hermesOutboxItems).getSingle();
      expect(recovered.state, HermesOutboxState.backoff);
      expect(recovered.reasonCode, HermesOutboxReasonCode.interruptedAttempt);
      expect(await store.releaseUnsentOutboxAttempt(first), isFalse);
      final replay = (await claim()).attempts.single;
      expect(replay.clientMessageId, first.clientMessageId);
      expect(replay.attemptFence, greaterThan(first.attemptFence));
      expect(await store.releaseUnsentOutboxAttempt(first), isFalse);
      expect(await store.releaseUnsentOutboxAttempt(replay), isTrue);
    },
  );

  test('connection recovery waives only connection delay', () async {
    final first = (await claim()).attempts.single;
    expect(
      await store.finishOutboxAttempt(
        first,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.networkUnavailable,
          retryAt: now.add(const Duration(minutes: 1)),
          countsAsAttempt: false,
        ),
      ),
      isTrue,
    );
    expect((await claim()).attempts, isEmpty);
    await store.resumeWaitingOutbox('gateway-1');
    final replay = (await claim()).attempts.single;
    expect(replay.clientMessageId, first.clientMessageId);
    expect(replay.attemptFence, greaterThan(first.attemptFence));
  });

  test(
    'crash discard persists unknown without replacing a later receipt',
    () async {
      await db
          .update(db.hermesChannelBindings)
          .write(
            const HermesChannelBindingsCompanion(
              rootChannelId: Value('channel-1'),
              routeKind: Value(HermesConversationRouteKind.legacyRoot),
            ),
          );
      context.e2eGateways.replace({'gateway-1'});
      await (db.update(
        db.messages,
      )..where((m) => m.id.equals(messageId))).write(
        const MessagesCompanion(
          requestMetadata: Value('{"hermesUnfinished":"request-1"}'),
        ),
      );
      final decision = await store.prepareCrashDiscard(messageId);
      expect(decision.requestId, 'request-1');
      final pending = await db.select(db.messages).getSingle();
      expect(jsonDecode(pending.requestMetadata!)['hermesDiscard'], 'unknown');
      await (db.update(
        db.messages,
      )..where((m) => m.id.equals(messageId))).write(
        const MessagesCompanion(
          requestMetadata: Value('{"hermesInterrupted":true}'),
        ),
      );
      await store.finishCrashDiscard(messageId);
      expect(
        (await db.select(db.messages).getSingle()).requestMetadata,
        '{"hermesInterrupted":true}',
      );
    },
  );
}
