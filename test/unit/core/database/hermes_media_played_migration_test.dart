// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Migrator, OrderingTerm, Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v51.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';

import '../../../helpers/test_database.dart';

const _uuid = '11111111-1111-4111-8111-111111111111';
const _voice = '22222222-2222-4222-8222-222222222222';
const _document = '33333333-3333-4333-8333-333333333333';
const _outboundVoice = '44444444-4444-4444-8444-444444444444';

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late int channelBindingId;
  late int conversationId;

  Future<void> insertAsset(
    String assetId,
    HermesMediaKind kind, {
    HermesMessageDirection direction = HermesMessageDirection.inbound,
  }) => db
      .into(db.hermesMediaAssets)
      .insert(
        HermesMediaAssetsCompanion.insert(
          assetId: assetId,
          generation: 1,
          direction: direction,
          kind: kind,
          mimeType: kind == HermesMediaKind.document
              ? 'text/plain'
              : 'audio/ogg',
          displayName: kind == HermesMediaKind.document
              ? 'Notes.txt'
              : 'Voice reply.ogg',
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

  Future<int> receiveMedia({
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
    return db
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
  }

  setUp(() async {
    db = createTestDatabase();
    repository = DriftHermesMessengerRepository(db);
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
    await insertAsset(
      _outboundVoice,
      HermesMediaKind.voice,
      direction: HermesMessageDirection.outbound,
    );
  });

  tearDown(() => db.close());

  test('a v50 database gains the column and only its received recordings '
      'are backfilled', () async {
    final voiceLink = await receiveMedia(
      assetId: _voice,
      eventId: 'event-1',
      sequence: 1,
    );
    final documentLink = await receiveMedia(
      assetId: _document,
      eventId: 'event-2',
      sequence: 2,
    );
    // A settled outbound send of a recording: it is played by direction, so
    // the backfill must leave it alone rather than invent a moment for it.
    final queued = await repository.queueMedia(
      conversationId: conversationId,
      asset: const HermesMediaAssetVersion(_outboundVoice, 1),
    );
    final uploadLink =
        (await (db.select(db.hermesMessageMedia)..where(
                  (row) => row.role.equalsValue(HermesMediaLinkRole.upload),
                ))
                .getSingle())
            .id;
    expect(queued.localMessageId, isPositive);

    final before = await db
        .customSelect(
          'SELECT id,asset_id,event_id,role,direction,created_at '
          'FROM hermes_message_media ORDER BY id',
        )
        .get();
    expect(before, hasLength(3));

    // Back to v50: the column is the whole difference between the versions.
    await db.customStatement(
      'ALTER TABLE hermes_message_media DROP COLUMN first_played_at',
    );
    expect(
      (await db.customSelect('PRAGMA table_info(hermes_message_media)').get())
          .map((row) => row.read<String>('name')),
      isNot(contains('first_played_at')),
    );

    final migrationTime = DateTime.utc(2026, 9, 19, 9, 30);
    await migrateToV51(Migrator(db), db, now: () => migrationTime);

    final rows = await (db.select(
      db.hermesMessageMedia,
    )..orderBy([(row) => OrderingTerm.asc(row.id)])).get();
    final stamps = {for (final row in rows) row.id: row.firstPlayedAt?.toUtc()};
    expect(stamps[voiceLink], migrationTime);
    expect(stamps[documentLink], isNull);
    expect(stamps[uploadLink], isNull);

    // Nothing else moved: same rows, same identity, same creation moments.
    expect(
      (await db
              .customSelect(
                'SELECT id,asset_id,event_id,role,direction,created_at '
                'FROM hermes_message_media ORDER BY id',
              )
              .get())
          .map((row) => row.data),
      before.map((row) => row.data),
    );
    expect(await db.select(db.hermesMediaAssets).get(), hasLength(3));
  });

  test(
    'the backfilled history reads as played and new arrivals do not',
    () async {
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
      expect(bindingId, isPositive);
      final old = await receiveMedia(
        assetId: _voice,
        eventId: 'event-1',
        sequence: 1,
      );
      expect(old, isPositive);

      await db.customStatement(
        'ALTER TABLE hermes_message_media DROP COLUMN first_played_at',
      );
      await migrateToV51(
        Migrator(db),
        db,
        now: () => DateTime.utc(2026, 9, 19, 9, 30),
      );

      final upgraded = (await db.select(db.hermesMessageMedia).getSingle());
      expect(upgraded.firstPlayedAt, isNotNull);

      // Media that arrives after the update is still unplayed.
      final fresh = await receiveMedia(
        assetId: _voice,
        eventId: 'event-9',
        sequence: 9,
      );
      expect(
        (await (db.select(
          db.hermesMessageMedia,
        )..where((row) => row.id.equals(fresh))).getSingle()).firstPlayedAt,
        isNull,
      );
    },
  );
}
