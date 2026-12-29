// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

import '../../../helpers/test_database.dart';

const _id = '11111111-1111-4111-8111-111111111111';
const _other = '22222222-2222-4222-8222-222222222222';
const _version = HermesMediaAssetVersion(_other, 1);
const _identity = HermesMediaRemoteIdentity(
  accountGeneration: _id,
  gatewayGeneration: _id,
  deviceId: _id,
  deviceGeneration: _id,
);

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late HermesAccountAuthority authority;
  late int conversation;
  late int acceptedSends;
  setUp(() async {
    db = createTestDatabase();
    authority = HermesAccountAuthority();
    acceptedSends = 0;
    repository = DriftHermesMessengerRepository(
      db,
      accountAuthority: authority,
      onLocalSendAccepted: () => acceptedSends++,
    );
    await repository.adoptRecipient(
      const HermesRecipientAdoption(
        gatewayId: _id,
        registeredRecipientId: _id,
        registeredDeviceGeneration: _id,
        protocol: HermesRecipientProtocol.version2,
        expectedStoredEpoch: null,
      ),
    );
    await repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: _id,
        gateways: [
          HermesTopologyGateway(
            gatewayId: _id,
            channels: [
              HermesTopologyChannel(
                channelId: _id,
                displayName: 'Synthetic',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
    conversation = (await repository.findConversationId(
      gatewayId: _id,
      channelId: _id,
    ))!;
    // Synthetic SQL proof exercises transfer fences, not physical vault checks.
    await db
        .into(db.hermesMediaAssets)
        .insert(
          HermesMediaAssetsCompanion.insert(
            assetId: _other,
            generation: 1,
            direction: HermesMessageDirection.outbound,
            kind: HermesMediaKind.document,
            mimeType: 'text/plain',
            displayName: 'Synthetic.txt',
            plaintextSize: const Value(3),
            plaintextSha256: Value('ab' * 32),
            localCiphertextSize: const Value(163),
            localCiphertextSha256: Value('cd' * 32),
            envelopeVersion: const Value(1),
            keyVersion: const Value(1),
            localName: '$_other.uhm',
            state: HermesMediaAssetState.ready,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        );
  });
  tearDown(() => db.close());

  Future<
    ({
      HermesQueuedText queued,
      HermesOutboxAttemptFence attempt,
      HermesMediaTransfer transfer,
      HermesMediaRemoteStartReceipt? receipt,
    })
  >
  prepare({
    bool beginRemote = true,
    HermesMediaRemoteIdentity identity = _identity,
  }) async {
    final queued = await repository.queueMedia(
      conversationId: conversation,
      asset: _version,
    );
    final attempt = (await repository.claimEligibleOutboxAttempts(
      _id,
    )).attempts.single;
    final transfer = (await repository.prepareOutboundMedia(
      outbox: attempt,
      identity: identity,
    ))!;
    HermesMediaRemoteStartReceipt? receipt;
    if (beginRemote) {
      expect(
        await repository.beginMediaRemoteAction(
          attempt,
          transfer,
          onFirstWrite: (value) => receipt = value,
        ),
        isTrue,
      );
      expect(receipt, isNotNull);
    }
    return (
      queued: queued,
      attempt: attempt,
      transfer: transfer,
      receipt: receipt,
    );
  }

  for (final echoFirst in [false, true]) {
    test('accepted media counts once with echoFirst=$echoFirst', () async {
      final work = await prepare();
      final acceptance = HermesOutboxAcceptance(
        relayMessageId: work.queued.clientMessageId,
        eventId: _id,
        sequence: 1,
      );
      if (echoFirst) {
        await repository.markOutboxItemAccepted(
          gatewayId: _id,
          channelId: _id,
          clientMessageId: work.queued.clientMessageId,
          relayMessageId: work.queued.clientMessageId,
          eventId: _id,
          sequence: 1,
        );
      }
      for (var i = 0; i < 2; i++) {
        await repository.finishOutboundMedia(
          outbox: work.attempt,
          transfer: work.transfer,
          state: HermesMediaTransferState.ready,
          relayMediaId: _other,
          acceptance: acceptance,
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect(acceptedSends, 1);
    });
  }

  test('cancelled media and upload alone record no accepted send', () async {
    final work = await prepare();
    await repository.finishOutboundMedia(
      outbox: work.attempt,
      transfer: work.transfer,
      state: HermesMediaTransferState.ready,
      relayMediaId: _other,
    );
    expect(acceptedSends, 0);
    await repository.cancelMessage(work.queued.localMessageId);
    await repository.finishOutboundMedia(
      outbox: work.attempt,
      transfer: work.transfer,
      state: HermesMediaTransferState.ready,
      relayMediaId: _other,
      acceptance: HermesOutboxAcceptance(
        relayMessageId: work.queued.clientMessageId,
        eventId: _id,
        sequence: 1,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(acceptedSends, 0);
  });

  test(
    'abandoned never-dispatched media releases only its exact claim',
    () async {
      final work = await prepare(beginRemote: false);
      expect(
        await repository.settleAbandonedOutboundMedia(
          outbox: work.attempt,
          transfer: work.transfer,
          retryAt: DateTime.now().add(const Duration(minutes: 1)),
        ),
        isTrue,
      );
      final row = await db.select(db.hermesOutboxItems).getSingle();
      expect(row.state, HermesOutboxState.queued);
      expect(row.retryCount, 0);
      expect(row.firstAttemptAt, isNull);
      expect(row.lastAttemptAt, isNull);
      expect(row.nextAttemptAt, isNull);
      expect(row.attemptFence, work.attempt.attemptFence + 1);
      final media = (await repository.loadOutboundMedia(
        work.queued.localMessageId,
      ))!;
      expect(media.mediaActionId, work.transfer.mediaActionId);
      expect(media.asset.version, work.transfer.asset.version);
      expect(media.state, HermesMediaTransferState.pending);
      expect(media.remoteStartedAt, isNull);
      expect(media.fence, work.transfer.fence + 1);
      expect(
        await repository.settleAbandonedOutboundMedia(
          outbox: work.attempt,
          transfer: work.transfer,
          retryAt: DateTime.now(),
        ),
        isFalse,
      );
      final retry = (await repository.claimEligibleOutboxAttempts(
        _id,
      )).attempts.single;
      expect(retry.clientMessageId, work.queued.clientMessageId);
    },
  );

  test(
    'a first remote-start receipt refunds once and keeps the original cancellation',
    () async {
      final work = await prepare();
      final before = (await repository.loadOutboundMedia(
        work.queued.localMessageId,
      ))!;
      final marker = before.remoteStartedAt!;
      // A stale pre-write snapshot and the same successful begin cannot mint
      // a second receipt from an existing marker.
      expect(
        await repository.beginMediaRemoteAction(
          work.attempt,
          work.transfer,
          onFirstWrite: (_) => fail('The marker already exists'),
        ),
        isTrue,
      );
      Future<bool> refund() => repository.settleAbandonedOutboundMedia(
        outbox: work.attempt,
        transfer: work.transfer,
        retryAt: DateTime.now(),
        refusedFirstUpload: work.receipt!,
      );
      expect(await refund(), isTrue);
      expect(await refund(), isFalse);
      final refunded = await db.select(db.hermesOutboxItems).getSingle();
      expect(refunded.state, HermesOutboxState.queued);
      expect(refunded.attemptFence, work.attempt.attemptFence + 1);
      expect(refunded.retryCount, 0);
      expect(refunded.firstAttemptAt, isNull);
      expect(refunded.lastAttemptAt, isNull);
      final pending = (await repository.loadOutboundMedia(
        work.queued.localMessageId,
      ))!;
      expect(pending.state, HermesMediaTransferState.pending);
      expect(pending.fence, before.fence + 1);
      expect(pending.remoteStartedAt, marker);

      await repository.cancelMessage(work.queued.localMessageId);
      final cancellation = (await repository.claimMediaCancellations(
        _id,
        _identity,
      )).single;
      expect(cancellation.outbox.firstAttemptAt, marker);
      expect(cancellation.outbox.outboxId, work.attempt.outboxId);
      expect(cancellation.outbox.clientMessageId, work.queued.clientMessageId);
      expect(cancellation.transfer.id, work.transfer.id);
      expect(cancellation.transfer.mediaActionId, work.transfer.mediaActionId);
      expect(
        await repository.finishMediaCancellation(cancellation, cancelled: true),
        isTrue,
      );
      final cancelled = await db.select(db.hermesOutboxItems).getSingle();
      expect(cancelled.firstAttemptAt, isNull);
      expect(cancelled.lastAttemptAt, isNull);
      final media = (await repository.loadOutboundMedia(
        work.queued.localMessageId,
      ))!;
      expect(media.cancelState, HermesMediaCancelState.cancelled);
      expect(media.id, work.transfer.id);
      expect(media.remoteStartedAt, marker);
    },
  );

  test(
    'abandoned remote-started media keeps uncertainty and retry accounting',
    () async {
      final work = await prepare();
      final before = await db.select(db.hermesOutboxItems).getSingle();
      final retryAt = DateTime.now().add(const Duration(minutes: 3));
      expect(
        await repository.settleAbandonedOutboundMedia(
          outbox: work.attempt,
          transfer: work.transfer,
          retryAt: retryAt,
        ),
        isTrue,
      );
      final row = await db.select(db.hermesOutboxItems).getSingle();
      expect(row.state, HermesOutboxState.backoff);
      expect(row.retryCount, work.attempt.retryCount);
      expect(row.firstAttemptAt, before.firstAttemptAt);
      expect(row.lastAttemptAt, before.lastAttemptAt);
      expect(
        row.nextAttemptAt!.millisecondsSinceEpoch ~/ 1000,
        retryAt.millisecondsSinceEpoch ~/ 1000,
      );
      expect(row.reasonCode, HermesOutboxReasonCode.interruptedAttempt);
      expect(row.attemptFence, work.attempt.attemptFence);
      final media = (await repository.loadOutboundMedia(
        work.queued.localMessageId,
      ))!;
      expect(media.state, HermesMediaTransferState.outcomeUnknown);
      expect(media.remoteStartedAt, isNotNull);
      expect(media.mediaActionId, work.transfer.mediaActionId);
      expect(media.identity, work.transfer.identity);
      expect(media.fence, work.transfer.fence + 1);
      expect(
        (await repository.claimEligibleOutboxAttempts(_id)).attempts,
        isEmpty,
      );
    },
  );

  for (final hasReceipt in [false, true]) {
    test(
      'media cleanup preserves durable backoff with receipt=$hasReceipt',
      () async {
        final work = await prepare();
        final retryAt = DateTime.now().add(const Duration(minutes: 7));
        await repository.finishOutboxAttempt(
          work.attempt,
          HermesOutboxOutcome.temporary(
            reasonCode: HermesOutboxReasonCode.quota,
            retryAt: retryAt,
          ),
        );
        final before = await db.select(db.hermesOutboxItems).getSingle();
        expect(
          await repository.settleAbandonedOutboundMedia(
            outbox: work.attempt,
            transfer: work.transfer,
            retryAt: DateTime.now(),
            refusedFirstUpload: hasReceipt ? work.receipt! : null,
          ),
          !hasReceipt,
        );
        expect(await db.select(db.hermesOutboxItems).getSingle(), before);
        final media = (await repository.loadOutboundMedia(
          work.queued.localMessageId,
        ))!;
        expect(media.state, HermesMediaTransferState.outcomeUnknown);
      },
    );
  }

  for (final quarantine in [false, true]) {
    test(
      'refund respects the ${quarantine ? 'restore' : 'cancellation'} fence',
      () async {
        final work = await prepare();
        if (quarantine) {
          await repository.quarantineRestoredCandidate();
        } else {
          await repository.cancelMessage(work.queued.localMessageId);
        }
        final mediaBefore = await db.select(db.hermesMessageMedia).getSingle();
        final outboxBefore = await db.select(db.hermesOutboxItems).getSingle();
        for (final receipt in [null, work.receipt!]) {
          expect(
            await repository.settleAbandonedOutboundMedia(
              outbox: work.attempt,
              transfer: work.transfer,
              retryAt: DateTime.now(),
              refusedFirstUpload: receipt,
            ),
            isFalse,
          );
          expect(
            await db.select(db.hermesMessageMedia).getSingle(),
            mediaBefore,
          );
          expect(
            await db.select(db.hermesOutboxItems).getSingle(),
            outboxBefore,
          );
        }
      },
    );
  }

  test(
    'exact committed media acceptance wins over abandoned cleanup',
    () async {
      final work = await prepare();
      expect(
        await repository.finishOutboundMedia(
          outbox: work.attempt,
          transfer: work.transfer,
          state: HermesMediaTransferState.ready,
          relayMediaId: _other,
          acceptance: HermesOutboxAcceptance(
            relayMessageId: work.queued.clientMessageId,
            eventId: _id,
            sequence: 1,
          ),
        ),
        isTrue,
      );
      final accepted = await db.select(db.hermesMessageMedia).getSingle();
      expect(
        await repository.settleAbandonedOutboundMedia(
          outbox: work.attempt,
          transfer: work.transfer,
          retryAt: DateTime.now(),
        ),
        isFalse,
      );
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(await db.select(db.hermesMessageMedia).getSingle(), accepted);
    },
  );

  for (final hasReceipt in [false, true]) {
    test(
      'abandoned cleanup rejects a superseded media owner with receipt=$hasReceipt',
      () async {
        final work = await prepare(beginRemote: hasReceipt);
        final replacement = (await repository.prepareOutboundMedia(
          outbox: work.attempt,
          identity: _identity,
        ))!;
        final before = await db.select(db.hermesMessageMedia).getSingle();
        final outboxBefore = await db.select(db.hermesOutboxItems).getSingle();
        expect(replacement.fence, greaterThan(work.transfer.fence));
        expect(
          await repository.settleAbandonedOutboundMedia(
            outbox: work.attempt,
            transfer: work.transfer,
            retryAt: DateTime.now(),
            refusedFirstUpload: work.receipt,
          ),
          isFalse,
        );
        expect(await db.select(db.hermesMessageMedia).getSingle(), before);
        expect(await db.select(db.hermesOutboxItems).getSingle(), outboxBefore);
        if (hasReceipt) {
          expect(
            await repository.settleAbandonedOutboundMedia(
              outbox: work.attempt,
              transfer: replacement,
              retryAt: DateTime.now(),
              refusedFirstUpload: work.receipt!,
            ),
            isFalse,
          );
          expect(await db.select(db.hermesMessageMedia).getSingle(), before);
          expect(
            await db.select(db.hermesOutboxItems).getSingle(),
            outboxBefore,
          );
        }
        expect(outboxBefore.state, HermesOutboxState.attempting);
      },
    );
  }

  test('abandoned cleanup rejects a changed recipient generation', () async {
    final work = await prepare();
    await db
        .update(db.hermesGatewayAccounts)
        .write(
          const HermesGatewayAccountsCompanion(deviceGeneration: Value(_other)),
        );
    final mediaBefore = await db.select(db.hermesMessageMedia).getSingle();
    final outboxBefore = await db.select(db.hermesOutboxItems).getSingle();
    for (final receipt in [null, work.receipt!]) {
      expect(
        await repository.settleAbandonedOutboundMedia(
          outbox: work.attempt,
          transfer: work.transfer,
          retryAt: DateTime.now(),
          refusedFirstUpload: receipt,
        ),
        isFalse,
      );
      expect(await db.select(db.hermesMessageMedia).getSingle(), mediaBefore);
      expect(await db.select(db.hermesOutboxItems).getSingle(), outboxBefore);
    }
  });

  test('a refund cannot release a superseding outbox claim', () async {
    final work = await prepare();
    final outbox = db.hermesOutboxItems;
    await (db.update(
      outbox,
    )..where((row) => row.id.equals(work.attempt.outboxId))).write(
      HermesOutboxItemsCompanion(
        attemptFence: Value(work.attempt.attemptFence + 1),
      ),
    );
    final mediaBefore = await db.select(db.hermesMessageMedia).getSingle();
    final outboxBefore = await db.select(outbox).getSingle();
    expect(
      await repository.settleAbandonedOutboundMedia(
        outbox: work.attempt,
        transfer: work.transfer,
        retryAt: DateTime.now(),
        refusedFirstUpload: work.receipt!,
      ),
      isFalse,
    );
    expect(await db.select(db.hermesMessageMedia).getSingle(), mediaBefore);
    expect(await db.select(outbox).getSingle(), outboxBefore);
  });

  for (final terminal in [false, true]) {
    test(
      'abandoned cleanup rejects ${terminal ? 'terminal' : 'unauthorized'} account',
      () async {
        final work = await prepare();
        if (terminal) {
          authority.observeTerminalAccount();
        } else {
          authority.observeRemoteAuthorizationRejection();
        }
        final mediaBefore = await db.select(db.hermesMessageMedia).getSingle();
        final outboxBefore = await db.select(db.hermesOutboxItems).getSingle();
        for (final receipt in [null, work.receipt!]) {
          expect(
            await repository.settleAbandonedOutboundMedia(
              outbox: work.attempt,
              transfer: work.transfer,
              retryAt: DateTime.now(),
              refusedFirstUpload: receipt,
            ),
            isFalse,
          );
          expect(
            await db.select(db.hermesMessageMedia).getSingle(),
            mediaBefore,
          );
          expect(
            await db.select(db.hermesOutboxItems).getSingle(),
            outboxBefore,
          );
        }
      },
    );
  }

  test(
    'changed remote identity moves uncertain media to review without stranding an attempt',
    () async {
      final work = await prepare();
      await repository.finishOutboxAttempt(
        work.attempt,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.interruptedAttempt,
          retryAt: DateTime.now().subtract(const Duration(seconds: 1)),
        ),
      );
      final retry = (await repository.claimEligibleOutboxAttempts(
        _id,
      )).attempts.single;
      final prepared = await repository.prepareOutboundMedia(
        outbox: retry,
        identity: const HermesMediaRemoteIdentity(
          accountGeneration: _other,
          gatewayGeneration: _id,
          deviceId: _id,
          deviceGeneration: _id,
        ),
      );
      expect(prepared, isNull);
      final row = await db.select(db.hermesOutboxItems).getSingle();
      expect(row.state, HermesOutboxState.needsReview);
      expect(row.attemptFence, greaterThan(retry.attemptFence));
      final media = (await repository.loadOutboundMedia(
        work.queued.localMessageId,
      ))!;
      expect(media.identity, _identity);
      expect(media.mediaActionId, work.transfer.mediaActionId);
      expect(media.asset.version, work.transfer.asset.version);
      expect(media.state, HermesMediaTransferState.failed);
      expect(
        (await repository.claimEligibleOutboxAttempts(_id)).attempts,
        isEmpty,
      );
      await expectLater(
        repository.retryMessage(work.queued.localMessageId),
        throwsA(isA<HermesMessengerException>()),
      );
    },
  );

  test(
    'empty caption uses one normal message, binding, outbox and media link',
    () async {
      final queued = await repository.queueMedia(
        conversationId: conversation,
        asset: _version,
      );
      expect((await db.select(db.messages).getSingle()).content, '');
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.queued,
      );
      final media = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      expect(media.asset.version, _version);
      expect(media.remoteStartedAt, isNull);
      expect(media.identity, isNull);
      expect(media.mediaActionId, isNot(queued.clientMessageId));
      final claims = await repository.claimEligibleOutboxAttempts(_id);
      expect(claims.attempts, hasLength(1));
    },
  );

  test('queue failure rolls back every message owner', () async {
    await (db.update(db.hermesMediaAssets)).write(
      const HermesMediaAssetsCompanion(
        state: Value(HermesMediaAssetState.unavailable),
      ),
    );
    await expectLater(
      repository.queueMedia(conversationId: conversation, asset: _version),
      throwsA(isA<HermesMediaUnavailableException>()),
    );
    expect(await db.select(db.messages).get(), isEmpty);
    expect(await db.select(db.hermesMessageMedia).get(), isEmpty);
  });

  test('settled remote cancellation retries with a fresh transfer', () async {
    final work = await prepare();
    await repository.cancelMessage(work.queued.localMessageId);
    final claim = (await repository.claimMediaCancellations(
      _id,
      _identity,
    )).single;
    expect(
      await repository.finishMediaCancellation(claim, cancelled: true),
      isTrue,
    );
    await repository.retryMessage(work.queued.localMessageId);
    expect(
      (await repository.claimEligibleOutboxAttempts(_id)).attempts,
      isEmpty,
    );
    final renewed = (await repository.claimMediaCancellations(
      _id,
      _identity,
    )).single;
    expect(
      await repository.finishMediaCancellation(renewed, cancelled: true),
      isTrue,
    );
    final fresh = (await repository.loadOutboundMedia(
      work.queued.localMessageId,
    ))!;
    expect(fresh.id, isNot(work.transfer.id));
    expect(fresh.mediaActionId, isNot(work.transfer.mediaActionId));
    expect(fresh.asset.version, work.transfer.asset.version);
    expect(fresh.cancelState, HermesMediaCancelState.none);
    expect(fresh.remoteStartedAt, isNull);
    expect(fresh.fence, greaterThan(claim.transfer.fence));
    final next = (await repository.claimEligibleOutboxAttempts(
      _id,
    )).attempts.single;
    expect(next.clientMessageId, work.queued.clientMessageId);
    expect(
      await repository.finishMediaCancellation(claim, cancelled: true),
      isFalse,
    );
    expect(
      await repository.finishOutboundMedia(
        outbox: work.attempt,
        transfer: work.transfer,
        state: HermesMediaTransferState.ready,
        relayMediaId: _other,
        acceptance: HermesOutboxAcceptance(
          relayMessageId: work.queued.clientMessageId,
          eventId: _id,
          sequence: 1,
        ),
      ),
      isFalse,
    );
  });

  test('retry cannot replace an action after relay identity changes', () async {
    final work = await prepare();
    await repository.cancelMessage(work.queued.localMessageId);
    final claim = (await repository.claimMediaCancellations(
      _id,
      _identity,
    )).single;
    await repository.finishMediaCancellation(claim, cancelled: true);
    await repository.retryMessage(work.queued.localMessageId);
    expect(
      await repository.claimMediaCancellations(
        _id,
        const HermesMediaRemoteIdentity(
          accountGeneration: _other,
          gatewayGeneration: _id,
          deviceId: _id,
          deviceGeneration: _id,
        ),
      ),
      isEmpty,
    );
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.needsReview,
    );
    expect(
      (await repository.loadOutboundMedia(
        work.queued.localMessageId,
      ))!.mediaActionId,
      work.transfer.mediaActionId,
    );
  });

  test(
    'late cancellation proof restores Retry after an unknown outcome',
    () async {
      final work = await prepare();
      await repository.cancelMessage(work.queued.localMessageId);
      final first = (await repository.claimMediaCancellations(
        _id,
        _identity,
      )).single;
      await repository.finishMediaCancellation(first, cancelled: true);
      await repository.retryMessage(work.queued.localMessageId);
      final uncertain = (await repository.claimMediaCancellations(
        _id,
        _identity,
      )).single;
      await repository.finishMediaCancellation(uncertain, cancelled: false);
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.needsReview,
      );
      final proof = (await repository.claimMediaCancellations(
        _id,
        _identity,
      )).single;
      await repository.finishMediaCancellation(proof, cancelled: true);
      final delivery =
          (await repository.watchConversationDelivery(conversation).first)
              .messages[work.queued.localMessageId]!;
      expect(delivery.canRetry, isTrue);
      await repository.retryMessage(work.queued.localMessageId);
      final renewed = (await repository.claimMediaCancellations(
        _id,
        _identity,
      )).single;
      await repository.finishMediaCancellation(renewed, cancelled: true);
      expect(
        (await repository.loadOutboundMedia(
          work.queued.localMessageId,
        ))!.mediaActionId,
        isNot(work.transfer.mediaActionId),
      );
    },
  );

  test('expired cancelled media offers Send again without Retry', () async {
    final work = await prepare();
    await repository.cancelMessage(work.queued.localMessageId);
    final claim = (await repository.claimMediaCancellations(
      _id,
      _identity,
    )).single;
    await repository.finishMediaCancellation(claim, cancelled: true);
    final old = DateTime.now().subtract(const Duration(days: 29));
    await (db.update(
      db.hermesOutboxItems,
    )..where((r) => r.id.equals(work.attempt.outboxId))).write(
      HermesOutboxItemsCompanion(
        firstAttemptAt: Value(old),
        lastAttemptAt: Value(old),
      ),
    );
    final delivery =
        (await repository.watchConversationDelivery(conversation).first)
            .messages[work.queued.localMessageId]!;
    expect(delivery.canRetry, isFalse);
    expect(delivery.status, HermesMessageDeliveryStatus.needsReview);
    final again = await repository.sendMessageAgainAsNew(
      work.queued.localMessageId,
    );
    expect(again.clientMessageId, isNot(work.queued.clientMessageId));
  });

  test(
    'expired failed media offers Retry, and Retry opens a review without touching media',
    () async {
      final work = await prepare();
      final old = DateTime.now().subtract(const Duration(days: 29));
      await (db.update(
        db.hermesOutboxItems,
      )..where((r) => r.id.equals(work.attempt.outboxId))).write(
        HermesOutboxItemsCompanion(
          state: const Value(HermesOutboxState.failed),
          reasonCode: const Value(HermesOutboxReasonCode.remoteRejected),
          firstAttemptAt: Value(old),
          lastAttemptAt: Value(old),
        ),
      );
      final mediaBefore = await db.select(db.hermesMessageMedia).get();
      final delivery =
          (await repository.watchConversationDelivery(conversation).first)
              .messages[work.queued.localMessageId]!;
      expect(delivery.status, HermesMessageDeliveryStatus.notSent);
      expect(delivery.canRetry, isTrue);
      expect(delivery.canCancel, isFalse);

      await repository.retryMessage(work.queued.localMessageId);
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.needsReview,
      );
      expect(await db.select(db.hermesMessageMedia).get(), mediaBefore);
      expect(await repository.claimMediaCancellations(_id, _identity), isEmpty);
    },
  );

  test(
    'old failed media whose file is gone: Send again fails cleanly and the row stays in review',
    () async {
      final work = await prepare();
      final old = DateTime.now().subtract(const Duration(days: 29));
      await (db.update(
        db.hermesOutboxItems,
      )..where((r) => r.id.equals(work.attempt.outboxId))).write(
        HermesOutboxItemsCompanion(
          state: const Value(HermesOutboxState.failed),
          reasonCode: const Value(HermesOutboxReasonCode.remoteRejected),
          firstAttemptAt: Value(old),
          lastAttemptAt: Value(old),
        ),
      );
      final mediaBefore = await db.select(db.hermesMessageMedia).get();

      await repository.retryMessage(work.queued.localMessageId);
      final review = await db.select(db.hermesOutboxItems).getSingle();
      expect(review.state, HermesOutboxState.needsReview);
      // The rewritten timestamps disagree with this run's live clock record,
      // so the review reason is the clock one.
      expect(review.reasonCode, HermesOutboxReasonCode.clockInconsistent);
      expect(await db.select(db.hermesMessageMedia).get(), mediaBefore);

      // The file disappears after the review opened.
      await (db.update(
        db.hermesMediaAssets,
      )..where((a) => a.assetId.equals(_other))).write(
        const HermesMediaAssetsCompanion(
          state: Value(HermesMediaAssetState.unavailable),
          reasonCode: Value(HermesMediaReasonCode.missing),
        ),
      );
      final itemsBefore = await db.select(db.hermesOutboxItems).get();
      final messagesBefore = await db.select(db.messages).get();
      final bindingsBefore = await db.select(db.hermesMessageBindings).get();
      final mediaRowsBefore = await db.select(db.hermesMessageMedia).get();
      final assetsBefore = await db.select(db.hermesMediaAssets).get();
      final sendsBefore = acceptedSends;

      await expectLater(
        repository.sendMessageAgainAsNew(work.queued.localMessageId),
        throwsA(isA<HermesMediaUnavailableException>()),
      );

      expect(await db.select(db.hermesOutboxItems).get(), itemsBefore);
      expect(
        (await db.select(db.hermesOutboxItems).getSingle()).state,
        HermesOutboxState.needsReview,
      );
      expect(await db.select(db.messages).get(), messagesBefore);
      expect(await db.select(db.hermesMessageBindings).get(), bindingsBefore);
      expect(await db.select(db.hermesMessageMedia).get(), mediaRowsBefore);
      expect(await db.select(db.hermesMediaAssets).get(), assetsBefore);
      expect(acceptedSends, sendsBefore, reason: 'nothing new was accepted');
      expect(
        (await repository.claimEligibleOutboxAttempts(_id)).attempts,
        isEmpty,
        reason: 'the review still holds the queue and nothing is sent',
      );
      expect(await repository.claimMediaCancellations(_id, _identity), isEmpty);
    },
  );

  test('pending cancellation hides Retry and offers the review path', () async {
    final work = await prepare();
    await repository.cancelMessage(work.queued.localMessageId);
    final delivery =
        (await repository.watchConversationDelivery(conversation).first)
            .messages[work.queued.localMessageId]!;
    expect(delivery.canRetry, isFalse);
    expect(delivery.status, HermesMessageDeliveryStatus.needsReview);
    final again = await repository.sendMessageAgainAsNew(
      work.queued.localMessageId,
    );
    expect(again.localMessageId, isNot(work.queued.localMessageId));
  });

  test('ready upload is not Sent; cancel fences its late reply', () async {
    final work = await prepare();
    expect(
      await repository.finishOutboundMedia(
        outbox: work.attempt,
        transfer: work.transfer,
        state: HermesMediaTransferState.ready,
        relayMediaId: _other,
      ),
      isTrue,
    );
    expect(
      (await db.select(db.hermesOutboxItems).getSingle()).state,
      HermesOutboxState.attempting,
    );
    await repository.cancelMessage(work.queued.localMessageId);
    expect(
      await repository.finishOutboundMedia(
        outbox: work.attempt,
        transfer: work.transfer,
        state: HermesMediaTransferState.ready,
        relayMediaId: _other,
      ),
      isFalse,
    );
    final media = (await repository.loadOutboundMedia(
      work.queued.localMessageId,
    ))!;
    expect(media.cancelState, HermesMediaCancelState.requested);
    expect(media.fence, greaterThan(work.transfer.fence));
    await expectLater(
      repository.retryMessage(work.queued.localMessageId),
      throwsA(isA<HermesMessengerException>()),
    );
  });

  for (final rollback in [false, true]) {
    test('late media review exit with rollback=$rollback', () async {
      final work = await prepare();
      await db
          .update(db.hermesOutboxItems)
          .write(
            const HermesOutboxItemsCompanion(
              state: Value(HermesOutboxState.needsReview),
            ),
          );
      final exits = <Map<String, LogValue>>[];
      final committedMedia = <Future<HermesMessageMediaData>>[];
      final insideTransaction = <bool>[];
      repository.historyDiagnostics = (event, {required fields}) {
        if (event.id == 'sync.hermes_outbox_review_exit.observed') {
          exits.add(fields);
          insideTransaction.add(db.isInsideTransaction);
          committedMedia.add(db.select(db.hermesMessageMedia).getSingle());
        }
      };
      if (rollback) {
        await db.customStatement('''
          CREATE TRIGGER reject_media_receipt BEFORE UPDATE ON hermes_message_media
          BEGIN SELECT RAISE(ABORT, 'test media receipt rollback'); END
        ''');
      }

      final result = repository.finishOutboundMedia(
        outbox: work.attempt,
        transfer: work.transfer,
        state: HermesMediaTransferState.ready,
        relayMediaId: _other,
        acceptance: HermesOutboxAcceptance(
          relayMessageId: work.queued.clientMessageId,
          eventId: _id,
          sequence: 1,
        ),
      );
      if (rollback) {
        await expectLater(result, throwsA(isA<Exception>()));
        expect(
          (await db.select(db.hermesOutboxItems).getSingle()).state,
          HermesOutboxState.needsReview,
        );
        expect(exits, isEmpty);
      } else {
        expect(await result, isTrue);
        expect(exits, hasLength(1));
        expect(insideTransaction, [false]);
        expect(
          (await committedMedia.single).transferState,
          HermesMediaTransferState.ready,
        );
        expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      }
    });
  }

  test(
    'late exact committed result marks only its original message Sent',
    () async {
      final work = await prepare();
      await repository.cancelMessage(work.queued.localMessageId);
      expect(
        await repository.finishOutboundMedia(
          outbox: work.attempt,
          transfer: work.transfer,
          state: HermesMediaTransferState.ready,
          relayMediaId: _other,
          acceptance: HermesOutboxAcceptance(
            relayMessageId: work.queued.clientMessageId,
            eventId: _id,
            sequence: 1,
          ),
        ),
        isTrue,
      );
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(
        (await db.select(db.messages).getSingle()).status,
        MessageStatus.sent,
      );
      expect(
        (await repository.loadOutboundMedia(
          work.queued.localMessageId,
        ))!.cancelState,
        HermesMediaCancelState.rejectedCommitted,
      );
      await repository.quarantineRestoredCandidate();
      expect(
        (await repository.loadOutboundMedia(
          work.queued.localMessageId,
        ))!.restoreQuarantined,
        isTrue,
      );
    },
  );

  test(
    'local cancel retains IDs and allows a deliberate retry without DELETE',
    () async {
      final queued = await repository.queueMedia(
        conversationId: conversation,
        asset: _version,
      );
      final before = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      await repository.cancelMessage(queued.localMessageId);
      final cancelled = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      expect(cancelled.remoteStartedAt, isNull);
      expect(cancelled.cancelState, HermesMediaCancelState.cancelled);
      await repository.retryMessage(queued.localMessageId);
      final retried = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      expect(retried.mediaActionId, before.mediaActionId);
      expect(retried.cancelState, HermesMediaCancelState.none);
    },
  );

  test(
    'restart keeps IDs, increments fences and requires status reconciliation',
    () async {
      final work = await prepare();
      repository = DriftHermesMessengerRepository(db);
      await repository.recoverInterruptedOutbox();
      final recovered = (await repository.loadOutboundMedia(
        work.queued.localMessageId,
      ))!;
      expect(recovered.mediaActionId, work.transfer.mediaActionId);
      expect(recovered.identity, _identity);
      expect(recovered.state, HermesMediaTransferState.outcomeUnknown);
      expect(recovered.fence, greaterThan(work.transfer.fence));
      expect(
        await repository.finishOutboundMedia(
          outbox: work.attempt,
          transfer: work.transfer,
          state: HermesMediaTransferState.ready,
          relayMediaId: _other,
        ),
        isFalse,
      );
    },
  );

  test(
    'restore quarantine blocks even an exact late committed result',
    () async {
      final work = await prepare();
      await repository.quarantineRestoredCandidate();
      expect(
        await repository.finishOutboundMedia(
          outbox: work.attempt,
          transfer: work.transfer,
          state: HermesMediaTransferState.ready,
          relayMediaId: _other,
          acceptance: HermesOutboxAcceptance(
            relayMessageId: work.queued.clientMessageId,
            eventId: _id,
            sequence: 1,
          ),
        ),
        isFalse,
      );
      expect(
        (await repository.loadOutboundMedia(
          work.queued.localMessageId,
        ))!.restoreQuarantined,
        isTrue,
      );
    },
  );

  test(
    'cancel debt survives a control crash and cannot clear a new generation',
    () async {
      final work = await prepare();
      await repository.cancelMessage(work.queued.localMessageId);
      final claim = (await repository.claimMediaCancellations(
        _id,
        _identity,
      )).single;
      expect(claim.transfer.mediaActionId, work.transfer.mediaActionId);
      expect(
        (await repository.loadOutboundMedia(
          work.queued.localMessageId,
        ))!.cancelState,
        HermesMediaCancelState.attempting,
      );
      repository = DriftHermesMessengerRepository(db);
      await repository.recoverInterruptedOutbox();
      expect(
        await repository.finishMediaCancellation(claim, cancelled: true),
        isFalse,
      );
      final next = (await repository.claimMediaCancellations(
        _id,
        _identity,
      )).single;
      expect(next.transfer.fence, greaterThan(claim.transfer.fence));
      expect(
        await repository.finishMediaCancellation(next, cancelled: false),
        isTrue,
      );
      final retry = (await repository.claimMediaCancellations(
        _id,
        _identity,
      )).single;
      expect(
        await repository.finishMediaCancellation(retry, cancelled: true),
        isTrue,
      );
      expect(await repository.claimMediaCancellations(_id, _identity), isEmpty);
      expect(
        (await repository.loadOutboundMedia(
          work.queued.localMessageId,
        ))!.cancelState,
        HermesMediaCancelState.cancelled,
      );
      expect(
        (await db.select(db.messages).getSingle()).status,
        MessageStatus.cancelled,
      );
    },
  );

  test(
    'chatapp-wawyp: stale cancellation debt cannot starve a new identity',
    () async {
      final old = await prepare();
      await repository.cancelMessage(old.queued.localMessageId);
      final debt = (await repository.loadOutboundMedia(
        old.queued.localMessageId,
      ))!;
      await db
          .update(db.hermesGatewayAccounts)
          .write(
            const HermesGatewayAccountsCompanion(
              deviceGeneration: Value(_other),
            ),
          );
      const replacement = HermesMediaRemoteIdentity(
        accountGeneration: _id,
        gatewayGeneration: _id,
        deviceId: _id,
        deviceGeneration: _other,
      );
      final fresh = await prepare(identity: replacement);
      await repository.cancelMessage(fresh.queued.localMessageId);
      final claim = (await repository.claimMediaCancellations(
        _id,
        replacement,
      )).single;
      expect(claim.outbox.localMessageId, fresh.queued.localMessageId);
      expect(claim.transfer.identity, replacement);
      expect(
        await repository.finishMediaCancellation(claim, cancelled: true),
        isTrue,
      );
      // Explicit Retry must also renew cancellation past the older debt.
      await repository.retryMessage(fresh.queued.localMessageId);
      final renewed = (await repository.claimMediaCancellations(
        _id,
        replacement,
      )).single;
      expect(renewed.outbox.localMessageId, fresh.queued.localMessageId);
      expect(
        await repository.finishMediaCancellation(renewed, cancelled: true),
        isTrue,
      );
      final retained = (await repository.loadOutboundMedia(
        old.queued.localMessageId,
      ))!;
      expect(retained.identity, debt.identity);
      expect(retained.fence, debt.fence);
      expect(retained.cancelState, HermesMediaCancelState.requested);
    },
  );

  test('cancel claim rejects a changed immutable quartet', () async {
    final work = await prepare();
    await repository.cancelMessage(work.queued.localMessageId);
    expect(
      await repository.claimMediaCancellations(
        _id,
        const HermesMediaRemoteIdentity(
          accountGeneration: _other,
          gatewayGeneration: _id,
          deviceId: _id,
          deviceGeneration: _id,
        ),
      ),
      isEmpty,
    );
    expect(
      (await repository.loadOutboundMedia(
        work.queued.localMessageId,
      ))!.cancelState,
      HermesMediaCancelState.requested,
    );
  });

  test(
    'send again retains the file but starts new message and action identities',
    () async {
      final work = await prepare();
      await repository.cancelMessage(work.queued.localMessageId);
      final again = await repository.sendMessageAgainAsNew(
        work.queued.localMessageId,
      );
      final next = (await repository.loadOutboundMedia(again.localMessageId))!;
      expect(again.clientMessageId, isNot(work.queued.clientMessageId));
      expect(next.mediaActionId, isNot(work.transfer.mediaActionId));
      expect(next.asset.version, _version);
      expect(next.identity, isNull);
      expect(next.remoteStartedAt, isNull);
    },
  );

  test('send again preserves an in-flight cancellation claim', () async {
    final work = await prepare();
    await repository.cancelMessage(work.queued.localMessageId);
    final claim = (await repository.claimMediaCancellations(
      _id,
      _identity,
    )).single;

    final again = await repository.sendMessageAgainAsNew(
      work.queued.localMessageId,
    );
    final applied = await repository.finishMediaCancellation(
      claim,
      cancelled: true,
    );
    final remaining = await repository.claimMediaCancellations(_id, _identity);
    expect(
      (applied: applied, remainingClaims: remaining.length),
      (applied: true, remainingClaims: 0),
    );

    final old = (await repository.loadOutboundMedia(
      work.queued.localMessageId,
    ))!;
    expect(old.mediaActionId, claim.transfer.mediaActionId);
    expect(old.cancelState, HermesMediaCancelState.cancelled);
    final next = (await repository.loadOutboundMedia(again.localMessageId))!;
    expect(again.localMessageId, isNot(work.queued.localMessageId));
    expect(again.clientMessageId, isNot(work.queued.clientMessageId));
    expect(next.mediaActionId, isNot(old.mediaActionId));
    expect(next.asset.version, old.asset.version);
    expect(next.state, HermesMediaTransferState.pending);
    expect(next.cancelState, HermesMediaCancelState.none);
    expect(await db.select(db.messages).get(), hasLength(2));
    expect(await db.select(db.hermesMessageMedia).get(), hasLength(2));
  });
}
