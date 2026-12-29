// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';

import '../../../helpers/test_database.dart';

const _id = '11111111-1111-4111-8111-111111111111';
const _other = '22222222-2222-4222-8222-222222222222';
const _version = HermesMediaAssetVersion(_other, 1);

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late int conversation;
  setUp(() async {
    db = createTestDatabase();
    repository = DriftHermesMessengerRepository(db);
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

  HermesRemoteEvent echo(
    String messageId, {
    String eventId = 'echo',
    int sequence = 1,
    String generation = _id,
    String digest =
        'abababababababababababababababababababababababababababababababab',
    int revision = 1,
  }) => HermesRemoteEvent(
    kind: HermesRemoteEventKind.message,
    channelId: _id,
    eventId: eventId,
    relayMessageId: messageId,
    clientMessageId: messageId,
    sequence: sequence,
    direction: HermesMessageDirection.outbound,
    text: '',
    createdAt: DateTime.fromMillisecondsSinceEpoch(1),
    media: HermesMediaEvent(
      mediaId: _other,
      kind: HermesMediaKind.document,
      mimeType: 'text/plain',
      displayName: 'Synthetic.txt',
      size: 3,
      sha256: digest,
      deviceId: _id,
      deviceGeneration: generation,
      capabilityRevision: revision,
      responsibility: HermesMediaResponsibility.mediaRequired,
    ),
  );
  Future<HermesMediaReceipt?> prepareEcho(HermesRemoteEvent event) async =>
      repository.prepareMediaReceipt(
        recovery: (await repository.loadGatewayRecovery(_id))!.fence,
        identity: HermesMediaRemoteIdentity(
          accountGeneration: _id,
          gatewayGeneration: _id,
          deviceId: _id,
          deviceGeneration: event.media!.deviceGeneration,
        ),
        event: event,
      );

  test(
    'durable receipt identity is immutable while a transient retry advances only its attempt fence',
    () async {
      final event = echo('receipt-authority');
      final recovery = (await repository.loadGatewayRecovery(_id))!.fence;
      const identity = HermesMediaRemoteIdentity(
        accountGeneration: _id,
        gatewayGeneration: _id,
        deviceId: _id,
        deviceGeneration: _id,
      );
      final first = (await repository.prepareMediaReceipt(
        recovery: recovery,
        identity: identity,
        event: event,
      ))!;
      await repository.finishMediaReceipt(
        first,
        failure: HermesMediaReasonCode.unavailable,
      );
      final restarted = DriftHermesMessengerRepository(
        db,
        now: () => DateTime.now().add(const Duration(seconds: 10)),
      );
      final next = (await restarted.prepareMediaReceipt(
        recovery: recovery,
        identity: identity,
        event: event,
      ))!;
      expect(next.id, first.id);
      expect(next.transferFence, greaterThan(first.transferFence));
      await expectLater(
        restarted.finishMediaReceipt(
          first,
          failure: HermesMediaReasonCode.unavailable,
        ),
        throwsA(isA<HermesMessengerException>()),
      );
    },
  );

  test(
    'explicit new receipt debt requires exact tuple, fence and current caller; failed renewal preserves old debt',
    () async {
      final event = echo('legacy-null-receipt');
      final legacy = (await prepareEcho(event))!;
      final before = await db.select(db.hermesMessageMedia).getSingle();
      const identity = HermesMediaRemoteIdentity(
        accountGeneration: _id,
        gatewayGeneration: _id,
        deviceId: _id,
        deviceGeneration: _id,
      );
      await expectLater(
        repository.requestRecipientMediaHistory(
          gatewayId: _id,
          receiptId: legacy.id,
          transferFence: legacy.transferFence,
          identity: identity,
          assetVersion: legacy.asset.version,
          requireCurrent: () => throw StateError('explicit request retired'),
        ),
        throwsStateError,
      );
      expect(await db.select(db.hermesMessageMedia).getSingle(), before);
      expect(
        await repository.requestRecipientMediaHistory(
          gatewayId: _id,
          receiptId: legacy.id,
          transferFence: legacy.transferFence + 1,
          identity: identity,
          assetVersion: legacy.asset.version,
          requireCurrent: () {},
        ),
        isFalse,
      );
      expect(
        await repository.requestRecipientMediaHistory(
          gatewayId: _id,
          receiptId: legacy.id,
          transferFence: legacy.transferFence,
          identity: const HermesMediaRemoteIdentity(
            accountGeneration: _other,
            gatewayGeneration: _id,
            deviceId: _id,
            deviceGeneration: _id,
          ),
          assetVersion: legacy.asset.version,
          requireCurrent: () {},
        ),
        isFalse,
      );
      expect(await db.select(db.hermesMessageMedia).getSingle(), before);
      expect(
        await repository.requestRecipientMediaHistory(
          gatewayId: _id,
          receiptId: legacy.id,
          transferFence: legacy.transferFence,
          identity: identity,
          assetVersion: legacy.asset.version,
          requireCurrent: () {},
        ),
        isTrue,
      );
      final after = await db.select(db.hermesMessageMedia).getSingle();
      expect(after.id, before.id);
      expect(after.eventId, before.eventId);
      expect(after.receiptMessageId, before.receiptMessageId);
      expect(after.assetId, before.assetId);
      expect(after.transferFence, before.transferFence + 1);
    },
  );

  test(
    'recipient renewal preserves event and asset identity and rolls back post-CAS caller loss',
    () async {
      final receipt = (await prepareEcho(echo('stored-original')))!;
      final before = await db.select(db.hermesMessageMedia).getSingle();
      const remote = HermesMediaRemoteIdentity(
        accountGeneration: _id,
        gatewayGeneration: _id,
        deviceId: _id,
        deviceGeneration: _id,
      );
      var checks = 0;
      await expectLater(
        repository.requestRecipientMediaHistory(
          gatewayId: _id,
          receiptId: receipt.id,
          transferFence: receipt.transferFence,
          assetVersion: receipt.asset.version,
          identity: remote,
          // The final guard is after the actual SQL write, inside its transaction.
          requireCurrent: () {
            if (++checks == 7) throw StateError('caller retired after SQL');
          },
        ),
        throwsStateError,
      );
      expect(checks, 7);
      expect(await db.select(db.hermesMessageMedia).getSingle(), before);
      expect(
        await repository.requestRecipientMediaHistory(
          gatewayId: _id,
          receiptId: receipt.id,
          transferFence: receipt.transferFence,
          assetVersion: HermesMediaAssetVersion(
            receipt.asset.version.assetId,
            receipt.asset.version.generation + 1,
          ),
          identity: remote,
          requireCurrent: () {},
        ),
        isFalse,
      );
      expect(await db.select(db.hermesMessageMedia).getSingle(), before);
      expect(
        await repository.requestRecipientMediaHistory(
          gatewayId: _id,
          receiptId: receipt.id,
          transferFence: receipt.transferFence,
          assetVersion: receipt.asset.version,
          identity: remote,
          requireCurrent: () {},
        ),
        isTrue,
      );
      final after = await db.select(db.hermesMessageMedia).getSingle();
      expect(after.transferFence, before.transferFence + 1);
      expect(after.assetId, before.assetId);
      expect(after.assetGeneration, before.assetGeneration);
      expect(after.eventId, before.eventId);
      expect(after.receiptMessageId, before.receiptMessageId);
    },
  );

  test(
    'echo prebinding survives repository restart and never adopts upload authority',
    () async {
      final queued = await repository.queueMedia(
        conversationId: conversation,
        asset: _version,
      );
      await db.customStatement(
        "UPDATE hermes_message_media SET relay_media_id='$_other'",
      );
      final original = (await db.select(db.hermesMessageMedia).getSingle());
      final first = (await prepareEcho(echo(queued.clientMessageId)))!;
      expect(first.asset.version, _version);
      expect(first.localDisposition, isNull);
      final pending = await repository.watchPendingMedia(conversation).first;
      expect(pending, hasLength(1));
      expect(pending.single.receiptId, first.id);
      expect(pending.single.transferFence, first.transferFence);
      expect(
        (await repository.watchMessageMedia(queued.localMessageId).first)!
            .version,
        _version,
      );
      expect(
        (await db.select(db.hermesMessageMedia).get())
            .where((r) => r.role == HermesMediaLinkRole.receipt)
            .single
            .messageBindingId,
        isNull,
      );
      repository = DriftHermesMessengerRepository(db);
      final retry = (await prepareEcho(echo(queued.clientMessageId)))!;
      expect(retry.id, first.id);
      expect(retry.transferFence, greaterThan(first.transferFence));
      expect(await db.select(db.hermesMessageMedia).get(), hasLength(2));
      expect(
        (await db.select(db.hermesMessageMedia).get())
            .where((r) => r.role == HermesMediaLinkRole.upload)
            .single,
        original,
      );
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
      expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
      await expectLater(
        prepareEcho(echo(queued.clientMessageId, sequence: 2)),
        throwsA(isA<HermesMessengerException>()),
      );
      await expectLater(
        prepareEcho(echo(queued.clientMessageId, revision: 2)),
        throwsA(isA<HermesMessengerException>()),
      );
      await expectLater(
        prepareEcho(echo('different-message')),
        throwsA(isA<HermesMessengerException>()),
      );
      await expectLater(
        prepareEcho(echo(queued.clientMessageId, digest: 'cd' * 32)),
        throwsA(isA<HermesMessengerException>()),
      );
    },
  );

  test(
    'another device receives app media without inventing an upload or saved proof',
    () async {
      final first = (await prepareEcho(echo('remote-message')))!;
      expect(first.asset.direction, HermesMessageDirection.inbound);
      expect(first.asset.state, HermesMediaAssetState.staging);
      expect(first.localDisposition, isNull);
      await expectLater(
        repository.finishMediaReceipt(
          first,
          failure: HermesMediaReasonCode.userDeclined,
        ),
        throwsFormatException,
      );
      expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      expect(await db.select(db.hermesMessageMedia).get(), hasLength(1));
      final retry = (await prepareEcho(echo('remote-message')))!;
      expect(retry.id, first.id);
      expect(retry.asset.version, first.asset.version);
    },
  );

  test(
    'verified receipt and safe prefix commit together; exact ACK alone advances A',
    () async {
      final queued = await repository.queueMedia(
        conversationId: conversation,
        asset: _version,
      );
      await db.customStatement(
        "UPDATE hermes_message_media SET relay_media_id='$_other'",
      );
      final event = echo(queued.clientMessageId);
      final work = (await prepareEcho(event))!;
      final initial = (await repository.loadGatewayRecovery(_id))!;
      Future<HermesGatewayRecoverySnapshot> persist(
        List<HermesRemoteEvent> events,
      ) => repository.persistNormalRealPage(
        HermesRecoveryRealPage(
          fence: initial.fence,
          requestedAfterCursor: 0,
          nextCursor: events.last.sequence,
          events: events,
        ),
      );
      await expectLater(
        persist([event.withMediaReceipt(work)]),
        throwsA(isA<HermesMessengerException>()),
      );
      expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
      await repository.finishMediaReceipt(work, verified: work.asset);
      // Later unsafe work must roll back both the first message acceptance and
      // the first saved disposition. The session chooses the safe prefix only.
      await expectLater(
        persist([
          event.withMediaReceipt(work),
          echo('later-message', eventId: 'later', sequence: 2),
        ]),
        throwsA(isA<HermesMessengerException>()),
      );
      expect((await repository.loadGatewayRecovery(_id))!.receiveCursor, 0);
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
      var row = await (db.select(
        db.hermesMessageMedia,
      )..where((r) => r.id.equals(work.id))).getSingle();
      expect(row.localDisposition, isNull);
      expect(row.messageBindingId, isNull);
      final committed = await persist([event.withMediaReceipt(work)]);
      expect(committed.receiveCursor, 1);
      expect(await repository.watchPendingMedia(conversation).first, isEmpty);
      expect(
        (await repository.watchMessageMedia(queued.localMessageId).first)!
            .version,
        _version,
      );
      expect(committed.pendingAckCursor, 1);
      expect(committed.acknowledgedCursor, 0);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      row = await (db.select(
        db.hermesMessageMedia,
      )..where((r) => r.id.equals(work.id))).getSingle();
      expect(row.localDisposition, HermesMediaLocalDisposition.saved);
      expect(row.relayDisposition, isNull);
      await expectLater(
        repository.confirmExactAcknowledgement(
          committed.fence,
          acknowledgedCursor: 1,
        ),
        throwsA(isA<HermesMessengerException>()),
      );
      final ack = await repository.loadMediaAcknowledgements(
        committed.fence,
        1,
      );
      final retry = await repository.loadMediaAcknowledgements(
        committed.fence,
        1,
      );
      expect(retry.single.toJson(), ack.single.toJson());
      expect(retry.single.id, ack.single.id);
      final invalid = HermesMediaAcknowledgement(
        identity: ack.single.identity,
        id: ack.single.id,
        transferFence: ack.single.transferFence + 1,
        eventId: ack.single.eventId,
        sequence: 1,
        mediaId: _other,
        disposition: HermesMediaLocalDisposition.saved,
        asset: ack.single.asset,
      );
      await expectLater(
        repository.confirmMediaAcknowledgement(committed.fence, 1, [invalid]),
        throwsA(isA<HermesMessengerException>()),
      );
      expect(
        (await repository.loadGatewayRecovery(_id))!.acknowledgedCursor,
        0,
      );
      final confirmed = await repository.confirmMediaAcknowledgement(
        committed.fence,
        1,
        ack,
      );
      expect(confirmed.acknowledgedCursor, 1);
      expect(confirmed.pendingAckCursor, isNull);
      expect(
        (await (db.select(
          db.hermesMessageMedia,
        )..where((r) => r.id.equals(work.id))).getSingle()).relayDisposition,
        HermesMediaRelayDisposition.saved,
      );
      expect(await db.select(db.hermesMessageBindings).get(), hasLength(1));
    },
  );

  Future<int> receipt({
    String event = 'echo',
    int sequence = 1,
    String generation = _id,
    int revision = 1,
    String mediaId = _other,
    int? channelOverride,
  }) async {
    final binding = await db.select(db.hermesMessageBindings).getSingle();
    return db
        .into(db.hermesMessageMedia)
        .insert(
          HermesMessageMediaCompanion.insert(
            role: HermesMediaLinkRole.receipt,
            receiptMessageId: const Value('synthetic-message'),
            messageBindingId: channelOverride == null
                ? Value(binding.id)
                : const Value.absent(),
            assetId: _other,
            assetGeneration: 1,
            channelBindingId: channelOverride ?? binding.channelBindingId,
            direction: HermesMessageDirection.outbound,
            relayMediaId: Value(mediaId),
            eventId: Value(event),
            eventSequence: Value(sequence),
            relayAccountGeneration: const Value(_id),
            relayGatewayGeneration: const Value(_id),
            appDeviceId: const Value(_id),
            appDeviceGeneration: Value(generation),
            capabilityRevisionAtEvent: Value(revision),
            responsibility: const Value(
              HermesMediaResponsibility.mediaRequired,
            ),
            inboundAttemptCount: const Value(0),
            transferState: HermesMediaTransferState.pending,
            cancelState: HermesMediaCancelState.none,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        );
  }

  test(
    'one upload and separate event/generation receipts share one message and asset',
    () async {
      final queued = await repository.queueMedia(
        conversationId: conversation,
        asset: _version,
      );
      final original = (await repository.loadOutboundMedia(
        queued.localMessageId,
      ))!;
      await receipt();
      await receipt(generation: _other);
      await receipt(event: 'reaction', sequence: 2);
      expect(await db.select(db.hermesMessageMedia).get(), hasLength(4));
      expect(await db.select(db.hermesMessageBindings).get(), hasLength(1));
      expect(await db.select(db.hermesMediaAssets).get(), hasLength(1));
      expect(
        (await repository.loadOutboundMedia(
          queued.localMessageId,
        ))!.mediaActionId,
        original.mediaActionId,
      );
      await repository.cancelMessage(queued.localMessageId);
      final receipts = await (db.select(
        db.hermesMessageMedia,
      )..where((r) => r.role.equalsValue(HermesMediaLinkRole.receipt))).get();
      expect(
        receipts.every(
          (r) =>
              r.cancelState == HermesMediaCancelState.none &&
              r.mediaActionId == null,
        ),
        isTrue,
      );
    },
  );

  test(
    'receipt identity rejects changed sequence, media, profile and cross-channel mapping',
    () async {
      await repository.queueMedia(
        conversationId: conversation,
        asset: _version,
      );
      await receipt();
      for (final next in <Future<int> Function()>[
        () => receipt(),
        () => receipt(sequence: 2),
        () => receipt(event: 'different'),
        () => receipt(mediaId: _id),
        () => receipt(revision: 2),
      ]) {
        await expectLater(next(), throwsA(anything));
      }
      final channel = await repository.bindChannel(
        gatewayId: _id,
        localDeviceId: _id,
        channelId: _other,
        displayName: 'Other',
      );
      final row =
          await (db.select(db.hermesChannelBindings)
                ..where((r) => r.conversationId.equals(channel.conversationId)))
              .getSingle();
      await expectLater(receipt(channelOverride: row.id), throwsA(anything));
      expect(await db.select(db.hermesMessageMedia).get(), hasLength(2));
    },
  );

  test('upload cannot become receipt or acquire a saved proof', () async {
    await repository.queueMedia(conversationId: conversation, asset: _version);
    await expectLater(
      db.customStatement("UPDATE hermes_message_media SET role='receipt'"),
      throwsA(anything),
    );
    await expectLater(
      db.customStatement(
        "UPDATE hermes_message_media SET local_disposition='saved'",
      ),
      throwsA(anything),
    );
    await receipt();
    await expectLater(
      db.customStatement(
        "UPDATE hermes_message_media SET cancel_state='requested' WHERE role='receipt'",
      ),
      throwsA(anything),
    );
    await db.customStatement(
      "UPDATE hermes_media_assets SET state='unavailable'",
    );
    await expectLater(
      db.customStatement(
        "UPDATE hermes_message_media SET local_disposition='saved' WHERE role='receipt'",
      ),
      throwsA(anything),
    );
  });
}
