// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';

import '../../../helpers/test_database.dart';

const _uuid = '11111111-1111-4111-8111-111111111111';
const _voice = '22222222-2222-4222-8222-222222222222';
const _document = '33333333-3333-4333-8333-333333333333';
const _voiceVersion = HermesMediaAssetVersion(_voice, 1);

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late int channelBindingId;
  late int conversationId;
  // A clock that never repeats, so a second write could not hide behind the
  // first one's timestamp.
  var clock = DateTime.utc(2026, 9, 19, 9);
  DateTime tick() => clock = clock.add(const Duration(minutes: 1));

  Future<void> insertAsset(String assetId, HermesMediaKind kind) => db
      .into(db.hermesMediaAssets)
      .insert(
        HermesMediaAssetsCompanion.insert(
          assetId: assetId,
          generation: 1,
          direction: HermesMessageDirection.inbound,
          kind: kind,
          mimeType: kind == HermesMediaKind.voice ? 'audio/ogg' : 'text/plain',
          displayName: kind == HermesMediaKind.voice
              ? 'Voice reply.ogg'
              : 'Notes.txt',
          plaintextSize: const Value(3),
          plaintextSha256: Value('ab' * 32),
          localCiphertextSize: const Value(163),
          localCiphertextSha256: Value('cd' * 32),
          envelopeVersion: const Value(1),
          keyVersion: const Value(1),
          localName: '$assetId.uhm',
          state: HermesMediaAssetState.ready,
          createdAt: DateTime.utc(2026, 9, 1),
          updatedAt: DateTime.utc(2026, 9, 1),
        ),
      );

  /// One received message plus the link row that carries its attachment.
  Future<(int localMessageId, int linkId)> receiveMedia({
    required String assetId,
    required String eventId,
    required int sequence,
  }) async {
    final localMessageId = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversationId,
            content: '',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
          ),
        );
    final bindingId = await db
        .into(db.hermesMessageBindings)
        .insert(
          HermesMessageBindingsCompanion.insert(
            channelBindingId: channelBindingId,
            localMessageId: localMessageId,
            author: HermesMessageAuthor.assistant,
            direction: HermesMessageDirection.inbound,
          ),
        );
    final linkId = await db
        .into(db.hermesMessageMedia)
        .insert(
          HermesMessageMediaCompanion.insert(
            role: HermesMediaLinkRole.receipt,
            receiptMessageId: Value('relay-$sequence'),
            messageBindingId: Value(bindingId),
            assetId: assetId,
            assetGeneration: 1,
            channelBindingId: channelBindingId,
            direction: HermesMessageDirection.inbound,
            relayMediaId: const Value(_document),
            eventId: Value(eventId),
            eventSequence: Value(sequence),
            relayAccountGeneration: const Value(_uuid),
            relayGatewayGeneration: const Value(_uuid),
            appDeviceId: const Value(_uuid),
            appDeviceGeneration: const Value(_uuid),
            capabilityRevisionAtEvent: const Value(1),
            responsibility: const Value(
              HermesMediaResponsibility.mediaRequired,
            ),
            inboundAttemptCount: const Value(0),
            transferState: HermesMediaTransferState.ready,
            cancelState: HermesMediaCancelState.none,
            createdAt: DateTime.utc(2026, 9, 1),
            updatedAt: DateTime.utc(2026, 9, 1),
          ),
        );
    return (localMessageId, linkId);
  }

  setUp(() async {
    db = createTestDatabase();
    clock = DateTime.utc(2026, 9, 19, 9);
    repository = DriftHermesMessengerRepository(db, now: tick);
    final channel = await repository.bindChannel(
      gatewayId: 'gateway-1',
      localDeviceId: 'device-1',
      channelId: 'channel-1',
      displayName: 'Hermes helper',
    );
    conversationId = channel.conversationId;
    channelBindingId =
        (await db.select(db.hermesChannelBindings).getSingle()).id;
    await insertAsset(_voice, HermesMediaKind.voice);
    await insertAsset(_document, HermesMediaKind.document);
  });

  tearDown(() => db.close());

  test('the first play is recorded once and a replay cannot move it', () async {
    final (_, linkId) = await receiveMedia(
      assetId: _voice,
      eventId: 'event-1',
      sequence: 1,
    );
    Future<HermesMessageMediaData> link() => (db.select(
      db.hermesMessageMedia,
    )..where((row) => row.id.equals(linkId))).getSingle();

    expect((await link()).firstPlayedAt, isNull);

    await repository.markMediaFirstPlayed(_voiceVersion);
    final first = (await link()).firstPlayedAt;
    expect(first, isNotNull);

    await repository.markMediaFirstPlayed(_voiceVersion);
    expect((await link()).firstPlayedAt, first);
  });

  test('an unknown asset and an unrelated generation are no-ops', () async {
    final (_, linkId) = await receiveMedia(
      assetId: _voice,
      eventId: 'event-1',
      sequence: 1,
    );
    await repository.markMediaFirstPlayed(
      const HermesMediaAssetVersion(_uuid, 1),
    );
    await repository.markMediaFirstPlayed(
      const HermesMediaAssetVersion(_voice, 2),
    );
    expect(
      (await (db.select(
        db.hermesMessageMedia,
      )..where((row) => row.id.equals(linkId))).getSingle()).firstPlayedAt,
      isNull,
    );
  });

  test(
    'the watched projection carries the stamp and follows the write',
    () async {
      final (localMessageId, _) = await receiveMedia(
        assetId: _voice,
        eventId: 'event-1',
        sequence: 1,
      );
      final seen = <HermesStoredMedia?>[];
      final subscription = repository
          .watchMessageMedia(localMessageId)
          .listen(seen.add);
      addTearDown(subscription.cancel);
      await pumpEventQueue();
      expect(seen.last!.firstPlayedAt, isNull);
      expect(seen.last!.played, isFalse);

      await repository.markMediaFirstPlayed(_voiceVersion);
      await pumpEventQueue();
      expect(seen.last!.firstPlayedAt, isNotNull);
      expect(seen.last!.played, isTrue);
    },
  );

  test('a document link is stamped too, but never reads as unplayed', () async {
    final (localMessageId, _) = await receiveMedia(
      assetId: _document,
      eventId: 'event-1',
      sequence: 1,
    );
    await repository.markMediaFirstPlayed(
      const HermesMediaAssetVersion(_document, 1),
    );
    final media = await repository.watchMessageMedia(localMessageId).first;
    expect(media!.kind, HermesMediaKind.document);
    expect(media.played, isTrue);
  });
}
