// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show OrderingTerm, Value;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_recovery.dart';
import 'package:unboundchat/services/e2e/e2e_binding_removal.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/test_database.dart';

const _gateway = 'gw-tombstone';
const _device = '11111111-1111-4111-8111-111111111111';
const _firstGeneration = '22222222-2222-4222-8222-222222222222';
const _nextGeneration = '33333333-3333-4333-8333-333333333333';
const _thirdGeneration = '66666666-6666-4666-8666-666666666666';
const _asset = '44444444-4444-4444-8444-444444444444';
const _relayGeneration = '55555555-5555-4555-8555-555555555555';
const _channel = 'channel-tombstone';
const _otherChannel = 'channel-tombstone-two';
const _digest =
    'abababababababababababababababababababababababababababababababab';

final class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getTemporaryPath() async => '$path/cache';
}

typedef _Diagnostic = ({LogEvent event, Map<String, LogValue> fields});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late MessageRepositoryImpl messages;
  late int conversationId;
  late List<_Diagnostic> diagnostics;
  Directory? vaultRoot;

  Future<HermesGatewayRecoverySnapshot> adopt(
    String generation, {
    String? previous,
  }) => repository.adoptRecipient(
    HermesRecipientAdoption(
      gatewayId: _gateway,
      registeredRecipientId: _device,
      registeredDeviceGeneration: generation,
      protocol: HermesRecipientProtocol.version2,
      expectedStoredEpoch: HermesStoredRecipientEpoch(
        recipientId: _device,
        deviceGeneration: previous,
      ),
    ),
  );

  setUp(() async {
    db = createTestDatabase();
    diagnostics = [];
    repository = DriftHermesMessengerRepository(
      db,
      historyDiagnostics: (event, {required fields}) =>
          diagnostics.add((event: event, fields: fields)),
    );
    messages = MessageRepositoryImpl(db);
    conversationId = (await repository.bindChannel(
      gatewayId: _gateway,
      localDeviceId: _device,
      channelId: _channel,
      displayName: 'Synthetic agent',
    )).conversationId;
    await adopt(_firstGeneration);
  });

  tearDown(() async {
    await repository.settleIconAssignments();
    await db.close();
  });

  HermesRemoteEvent event(
    String relayId,
    int sequence, {
    String? text,
    HermesRemoteEventKind kind = HermesRemoteEventKind.message,
    HermesMessageDirection direction = HermesMessageDirection.inbound,
    String? clientId,
    HermesMediaEvent? media,
    String channelId = _channel,
  }) => HermesRemoteEvent(
    kind: kind,
    channelId: channelId,
    eventId: '$relayId-event-$sequence',
    relayMessageId: relayId,
    clientMessageId: clientId,
    sequence: sequence,
    direction: direction,
    text: text ?? '$relayId text',
    createdAt: DateTime.utc(2026, 11, 1, 0, 0, sequence),
    media: media,
  );

  HermesMediaEvent requiredMedia(String generation, {String name = 'a.txt'}) =>
      HermesMediaEvent(
        mediaId: _asset,
        kind: HermesMediaKind.document,
        mimeType: 'text/plain',
        displayName: name,
        size: 3,
        sha256: _digest,
        deviceId: _device,
        deviceGeneration: generation,
        capabilityRevision: 1,
        responsibility: HermesMediaResponsibility.mediaRequired,
      );

  Future<HermesRecoveryFence> fence() async =>
      (await repository.loadGatewayRecovery(_gateway))!.fence;

  HermesRecoveryRealPage page(
    HermesRecoveryFence fence,
    List<HermesRemoteEvent> events, {
    int after = 0,
  }) => HermesRecoveryRealPage(
    fence: fence,
    requestedAfterCursor: after,
    nextCursor: events.last.sequence,
    events: events,
  );

  Future<HermesGatewayRecoverySnapshot> replay(
    List<HermesRemoteEvent> events, {
    int after = 0,
    HermesRemoteEventQuarantine? quarantine,
  }) async => repository.persistNormalRealPage(
    page(await fence(), events, after: after),
    quarantine: quarantine,
  );

  Future<HermesMediaReceipt?> prepare(HermesRemoteEvent event) async =>
      repository.prepareMediaReceipt(
        recovery: await fence(),
        identity: HermesMediaRemoteIdentity(
          accountGeneration: _relayGeneration,
          gatewayGeneration: _relayGeneration,
          deviceId: _device,
          deviceGeneration: event.media!.deviceGeneration,
        ),
        event: event,
      );

  Future<int> localIdFor(String relayId) async =>
      (await (db.select(db.hermesMessageBindings)
                ..where((table) => table.relayMessageId.equals(relayId)))
              .getSingle())
          .localMessageId;

  Future<List<String>> contents() async =>
      (await (db.select(db.messages)
                ..where((table) => table.conversationId.equals(conversationId))
                ..orderBy([(table) => OrderingTerm.asc(table.id)]))
              .get())
          .map((message) => message.content)
          .toList();

  Future<List<HermesMessageTombstone>> tombstones() =>
      db.select(db.hermesMessageTombstones).get();

  Future<HermesChannelBinding> channel() => (db.select(
    db.hermesChannelBindings,
  )..where((table) => table.channelId.equals(_channel))).getSingle();

  Future<int> bindOtherChannel() async => (await repository.bindChannel(
    gatewayId: _gateway,
    localDeviceId: _device,
    channelId: _otherChannel,
    displayName: 'Second synthetic agent',
  )).conversationId;

  /// Runs the vault's own cleanup over a throwaway media root and returns the
  /// directory its files live in.
  Future<Directory> collectUnusedMedia() async {
    const identity = LocalDataIdentity.guest();
    if (vaultRoot == null) {
      await Directory('build').create(recursive: true);
      final root = vaultRoot = await Directory(
        'build',
      ).createTemp('hermes-tombstone-');
      final oldPaths = PathProviderPlatform.instance;
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _Paths(root.absolute.path);
      addTearDown(() async {
        await HermesMediaVault.releaseClosedPartition(identity);
        PathProviderPlatform.instance = oldPaths;
        AppDirectories.clearCache();
        await root.delete(recursive: true);
        vaultRoot = null;
      });
    }
    await repository
        .createMediaVault(
          allowGuestE2e: true,
          identity: identity,
          admission: LocalDataWorkAdmissionBarrier(identity),
          exports: LocalDataExportOperationBarrier(),
          isCurrent: () => true,
        )
        .collectUnused();
    final accounts = Directory(
      '${vaultRoot!.absolute.path}/hermes_media/accounts',
    );
    return accounts.listSync().whereType<Directory>().single;
  }

  List<Map<String, LogValue>> tombstoneSkips() => [
    for (final entry in diagnostics)
      if (entry.event == LogEvents.apiHermesPathObserved &&
          entry.fields['stage'] == LogValue.token('local_delete_tombstone'))
        entry.fields,
  ];

  test(
    'a user delete stores ids only and reports one count after commit',
    () async {
      await replay([
        event('relay-r', 1, text: 'private body'),
        event('relay-k', 2, text: 'keep me'),
      ]);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await messages.deleteMessage(await localIdFor('relay-r'));

      expect(await contents(), ['keep me']);
      final tombstone = (await tombstones()).single;
      expect(tombstone.channelBindingId, (await channel()).id);
      expect(tombstone.relayMessageId, 'relay-r');
      expect(tombstone.clientMessageId, isNull);
      expect(tombstone.deletedAt, isNotNull);
      final written = logs.where(
        (line) => line.contains('local_delete_tombstone'),
      );
      expect(written, hasLength(1));
      expect(written.single, isNot(contains('private body')));
      expect(written.single, isNot(contains('relay-r')));
    },
  );

  test('re-add replay from cursor 0 keeps a deleted message gone', () async {
    await replay([
      event('relay-r', 1, text: 'deleted body'),
      event('relay-k', 2, text: 'keep me'),
    ]);
    await messages.deleteMessage(await localIdFor('relay-r'));
    final gatewayBefore = await db.select(db.hermesGatewayAccounts).get();
    final channelBefore = await channel();

    // Remove the agent through the real removal owner: it retires the
    // secure route only; the saved transcript and its database rows stay.
    FlutterSecureStorage.setMockInitialValues({
      'unboundchat.guest.e2e_gateways_v1': jsonEncode({
        _gateway: {
          'mode': 'e2e_v1',
          'url': 'wss://mailbox.example/e2e/v1',
          'routing': 'hosted',
        },
      }),
      for (final kind in ['state', 'authority'])
        'unboundchat.guest.e2e_v1.$_gateway.$kind': jsonEncode({'v': 1}),
    });
    final store = HermesE2eGatewayStore(
      identity: const LocalDataIdentity.guest(),
      requireCurrent: () {},
    );
    final removal = E2eBindingRemoval(
      store: store,
      stopBinding: (_) async {},
      clearPushTarget: (_) async {},
      publishRemoval: () async {},
      requireCurrent: () {},
    );
    await removal.removeBinding(_gateway);
    expect(await store.gateways(), isNot(contains(_gateway)));

    // Re-add the same agent connection: the gateway string finds its rows.
    final rebound = await repository.bindChannel(
      gatewayId: _gateway,
      localDeviceId: _device,
      channelId: _channel,
      displayName: 'Synthetic agent',
    );
    expect(rebound.conversationId, conversationId);
    expect(
      (await db.select(db.hermesGatewayAccounts).get()).map((row) => row.id),
      gatewayBefore.map((row) => row.id),
    );
    expect((await channel()).id, channelBefore.id);
    final adopted = await adopt(_nextGeneration, previous: _firstGeneration);
    expect(adopted.receiveCursor, 0);
    diagnostics.clear();

    final replayed = await replay([
      event('relay-r', 1, text: 'deleted body'),
      event('relay-k', 2, text: 'keep me'),
      event(
        'relay-r',
        3,
        kind: HermesRemoteEventKind.edit,
        text: 'deleted body, edited',
      ),
    ]);

    expect(await contents(), ['keep me']);
    expect(
      (await db.select(db.hermesMessageBindings).get()).map(
        (row) => row.relayMessageId,
      ),
      ['relay-k'],
    );
    expect(await tombstones(), hasLength(1));
    expect(replayed.receiveCursor, 3);
    expect((await channel()).lastAppliedSequence, 3);
    expect(tombstoneSkips(), [
      {
        'stage': LogValue.token('local_delete_tombstone'),
        'operation': LogValue.token('skipped'),
        'count': LogValue.count(2),
      },
    ]);
  });

  test('edit after delete stays gone', () async {
    await repository.applyRemoteEventBatch(
      gatewayId: _gateway,
      nextCursor: 1,
      events: [event('relay-r', 1, text: 'open card')],
    );
    await messages.deleteMessage(await localIdFor('relay-r'));

    await repository.applyRemoteEventBatch(
      gatewayId: _gateway,
      nextCursor: 2,
      events: [
        event(
          'relay-r',
          2,
          kind: HermesRemoteEventKind.edit,
          text: 'open card, edited live',
        ),
      ],
    );

    expect(await contents(), isEmpty);
    expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
    expect((await channel()).lastAppliedSequence, 2);
    expect((await repository.loadGatewayRecovery(_gateway))!.receiveCursor, 2);
  });

  test('applyRemotePage historical replay skips tombstone', () async {
    await repository.applyRemoteEventBatch(
      gatewayId: _gateway,
      nextCursor: 2,
      events: [
        event('relay-r', 1, text: 'deleted body'),
        event('relay-k', 2, text: 'keep me'),
      ],
    );
    await messages.deleteMessage(await localIdFor('relay-r'));

    await repository.applyRemoteEventBatch(
      gatewayId: _gateway,
      nextCursor: 3,
      events: [
        event('relay-r', 1, text: 'deleted body'),
        event('relay-k', 2, text: 'keep me'),
        event('relay-n', 3, text: 'new message'),
      ],
    );

    expect(await contents(), ['keep me', 'new message']);
    expect((await repository.loadGatewayRecovery(_gateway))!.receiveCursor, 3);
  });

  test('independent channel projection skips tombstone', () async {
    await replay([
      event('relay-r', 1, text: 'deleted body'),
      event('relay-k', 2, text: 'keep me'),
    ]);
    await messages.deleteMessage(await localIdFor('relay-r'));
    await adopt(_nextGeneration, previous: _firstGeneration);

    await repository.projectIndependentChannelEvents(
      page(await fence(), [
        event('relay-r', 1, text: 'deleted body'),
        event('relay-k', 2, text: 'keep me'),
      ]),
    );

    expect(await contents(), ['keep me']);
    expect(await tombstones(), hasLength(1));
  });

  test(
    'accept echo by clientMessageId, then edit by relay id, stays gone',
    () async {
      final queued = await repository.queueText(
        conversationId: conversationId,
        text: 'my send',
      );
      await messages.deleteMessage(queued.localMessageId);
      expect(
        (await tombstones()).single.clientMessageId,
        queued.clientMessageId,
      );
      expect((await tombstones()).single.relayMessageId, isNull);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);

      await repository.applyRemoteEventBatch(
        gatewayId: _gateway,
        nextCursor: 1,
        events: [
          event(
            'relay-mine',
            1,
            text: 'my send',
            direction: HermesMessageDirection.outbound,
            clientId: queued.clientMessageId,
          ),
        ],
      );
      expect((await tombstones()).single.relayMessageId, 'relay-mine');

      await repository.applyRemoteEventBatch(
        gatewayId: _gateway,
        nextCursor: 2,
        events: [
          event(
            'relay-mine',
            2,
            kind: HermesRemoteEventKind.edit,
            text: 'my send, edited',
            direction: HermesMessageDirection.outbound,
          ),
        ],
      );

      expect(await contents(), isEmpty);
      expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
      expect(await tombstones(), hasLength(1));
    },
  );

  test(
    'the production delete, with a sync queue, writes the tombstone',
    () async {
      await replay([event('relay-r', 1, text: 'deleted body')]);
      final id = await localIdFor('relay-r');
      // A never-sent create row: the delete plan removes it and hard-deletes.
      await db
          .into(db.syncQueue)
          .insert(
            SyncQueueCompanion.insert(
              entityType: 'message',
              entityId: id,
              operation: SyncOperation.create,
            ),
          );

      await MessageRepositoryImpl(db, SyncQueueManager(db)).deleteMessage(id);

      expect(await contents(), isEmpty);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      final tombstone = (await tombstones()).single;
      expect(tombstone.channelBindingId, (await channel()).id);
      expect(tombstone.relayMessageId, 'relay-r');
    },
  );

  test('the same relay id on a second channel still arrives', () async {
    final otherConversation = await bindOtherChannel();
    await replay([event('relay-r', 1, text: 'deleted body')]);
    await messages.deleteMessage(await localIdFor('relay-r'));

    await replay([
      event('relay-r', 2, text: 'other channel body', channelId: _otherChannel),
    ], after: 1);

    expect(await contents(), isEmpty);
    final other = await (db.select(
      db.messages,
    )..where((table) => table.conversationId.equals(otherConversation))).get();
    expect(other.map((message) => message.content), ['other channel body']);
    expect(await tombstones(), hasLength(1));
    expect(tombstoneSkips(), isEmpty);
  });

  test('a clash on the relay-id backfill does not refuse the echo', () async {
    final queued = await repository.queueText(
      conversationId: conversationId,
      text: 'my send',
    );
    await messages.deleteMessage(queued.localMessageId);
    await repository.applyRemoteEventBatch(
      gatewayId: _gateway,
      nextCursor: 1,
      events: [event('relay-x', 1, text: 'agent reply')],
    );
    await messages.deleteMessage(await localIdFor('relay-x'));

    // The echo of the deleted send carries relay-x, which the second
    // tombstone already holds: the backfill onto the first one is ignored.
    await repository.applyRemoteEventBatch(
      gatewayId: _gateway,
      nextCursor: 2,
      events: [
        event(
          'relay-x',
          2,
          text: 'my send',
          direction: HermesMessageDirection.outbound,
          clientId: queued.clientMessageId,
        ),
      ],
    );

    expect(await contents(), isEmpty);
    expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
    final rows = await (db.select(
      db.hermesMessageTombstones,
    )..orderBy([(table) => OrderingTerm.asc(table.id)])).get();
    expect(rows.map((row) => (row.relayMessageId, row.clientMessageId)), [
      (null, queued.clientMessageId),
      ('relay-x', null),
    ]);
    expect((await channel()).lastAppliedSequence, 2);
    expect((await repository.loadGatewayRecovery(_gateway))!.receiveCursor, 2);
  });

  test('a quarantined skip leaves the logged count', () async {
    final otherConversation = await bindOtherChannel();
    expect(otherConversation, isNot(conversationId));
    await replay([
      event('relay-a', 1, text: 'deleted body'),
      event('relay-file', 2, text: 'file caption'),
    ]);
    await messages.deleteMessage(await localIdFor('relay-a'));
    await messages.deleteMessage(await localIdFor('relay-file'));
    await adopt(_nextGeneration, previous: _firstGeneration);
    final withFile = event(
      'relay-file',
      2,
      text: 'file caption',
      media: requiredMedia(_nextGeneration),
    );
    final work = (await prepare(withFile))!;
    expect(work.userDeclined, isTrue);
    expect(await repository.finishMediaReceipt(work), isTrue);
    // Fault injection on this test database only: move the receipt to a
    // channel with no tombstone, so attach refuses the already skipped event
    // and the page quarantines it. The identity trigger forbids the move.
    await db.customStatement('DROP TRIGGER hermes_media_immutable_identity');
    final other = await (db.select(
      db.hermesChannelBindings,
    )..where((table) => table.channelId.equals(_otherChannel))).getSingle();
    await (db.update(db.hermesMessageMedia)
          ..where((row) => row.id.equals(work.id)))
        .write(HermesMessageMediaCompanion(channelBindingId: Value(other.id)));
    diagnostics.clear();
    final quarantined = <HermesRemoteEvent>[];

    final committed = await replay([
      event('relay-a', 1, text: 'deleted body'),
      withFile.withMediaReceipt(work),
    ], quarantine: (event, error) async => quarantined.add(event));

    expect(quarantined.map((event) => event.relayMessageId), ['relay-file']);
    expect(committed.recoveryState, HermesRecoveryState.missingAckProof);
    expect(await contents(), isEmpty);
    expect(tombstoneSkips(), [
      {
        'stage': LogValue.token('local_delete_tombstone'),
        'operation': LogValue.token('skipped'),
        'count': LogValue.count(1),
      },
    ]);
  });

  test('a new message with new ids still arrives', () async {
    await replay([event('relay-r', 1, text: 'deleted body')]);
    await messages.deleteMessage(await localIdFor('relay-r'));

    await replay([event('relay-n', 2, text: 'brand new')], after: 1);

    expect(await contents(), ['brand new']);
    expect(await tombstones(), hasLength(1));
  });

  test('send again as new still echoes', () async {
    final first = await repository.queueText(
      conversationId: conversationId,
      text: 'try again',
    );
    await (db.update(db.hermesOutboxItems)).write(
      const HermesOutboxItemsCompanion(
        state: Value(HermesOutboxState.needsReview),
        reasonCode: Value(HermesOutboxReasonCode.retryWindowExpired),
      ),
    );
    final again = await repository.sendMessageAgainAsNew(first.localMessageId);
    expect(again.clientMessageId, isNot(first.clientMessageId));
    // The user removes the abandoned copy; only its own id is tombstoned.
    await messages.deleteMessage(first.localMessageId);
    expect((await tombstones()).single.clientMessageId, first.clientMessageId);

    await repository.applyRemoteEventBatch(
      gatewayId: _gateway,
      nextCursor: 1,
      events: [
        event(
          'relay-again',
          1,
          text: 'try again',
          direction: HermesMessageDirection.outbound,
          clientId: again.clientMessageId,
        ),
      ],
    );

    final binding = await db.select(db.hermesMessageBindings).getSingle();
    expect(binding.localMessageId, again.localMessageId);
    expect(binding.relayMessageId, 'relay-again');
    expect(await contents(), ['try again']);
    expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
  });

  test('non-user deletes leave no tombstone', () async {
    final user = await repository.queueText(
      conversationId: conversationId,
      text: 'question',
    );
    final now = DateTime.now();
    await repository.applyRemoteEventBatch(
      gatewayId: _gateway,
      nextCursor: 2,
      events: [
        HermesRemoteEvent(
          kind: HermesRemoteEventKind.message,
          channelId: _channel,
          eventId: 'answer-event',
          relayMessageId: 'relay-answer',
          sequence: 1,
          direction: HermesMessageDirection.inbound,
          text: 'old answer',
          createdAt: now.add(const Duration(minutes: 1)),
        ),
        event('relay-k', 2, text: 'purged later'),
      ],
    );
    final placeholder = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: conversationId,
            content: '',
            role: MessageRole.assistant,
            status: MessageStatus.sent,
            createdAt: Value(now.add(const Duration(minutes: 2))),
          ),
        );

    // Resend removes the answer suffix, and sync purge hard-deletes rows.
    expect(
      await messages.commitUserMessageResend(
        conversationId: conversationId,
        userMessageId: user.localMessageId,
        assistantMessageId: placeholder,
      ),
      isTrue,
    );
    await ConversationRepositoryImpl(
      db,
    ).purgeDeletedMessage(await localIdFor('relay-k'));

    expect(await contents(), isNot(contains('old answer')));
    expect(await contents(), isNot(contains('purged later')));
    expect(await tombstones(), isEmpty);
  });

  test('tombstoned media-required replay is declined and ACKs', () async {
    await replay([event('relay-file', 1, text: 'file caption')]);
    await messages.deleteMessage(await localIdFor('relay-file'));
    await adopt(_nextGeneration, previous: _firstGeneration);
    final replayed = event(
      'relay-file',
      1,
      text: 'file caption',
      media: requiredMedia(_nextGeneration, name: 'deleted-file.txt'),
    );

    final work = (await prepare(replayed))!;
    expect(work.userDeclined, isTrue);
    expect(await repository.finishMediaReceipt(work), isTrue);
    final committed = await replay([replayed.withMediaReceipt(work)]);
    expect(committed.recoveryState, HermesRecoveryState.normal);
    expect(committed.receiveCursor, 1);
    expect(committed.pendingAckCursor, 1);
    final acknowledgements = await repository.loadMediaAcknowledgements(
      committed.fence,
      1,
    );
    expect(
      acknowledgements.single.disposition,
      HermesMediaLocalDisposition.failed,
    );
    // Until the ACK, a declined replay holds one asset row with the file's
    // metadata (no bytes) and one unbound receipt as the ACK proof.
    final asset = await db.select(db.hermesMediaAssets).getSingle();
    expect(
      (
        asset.displayName,
        asset.mimeType,
        asset.plaintextSize,
        asset.plaintextSha256,
      ),
      ('deleted-file.txt', 'text/plain', 3, _digest),
    );
    expect(asset.state, HermesMediaAssetState.staging);
    expect(asset.localCiphertextSize, isNull);
    expect(asset.localCiphertextSha256, isNull);
    final receipt = await db.select(db.hermesMessageMedia).getSingle();
    expect(receipt.role, HermesMediaLinkRole.receipt);
    expect(receipt.messageBindingId, isNull);
    expect(receipt.transferState, HermesMediaTransferState.ready);
    expect(receipt.transferReasonCode, HermesMediaReasonCode.userDeclined);
    expect(receipt.localDisposition, HermesMediaLocalDisposition.failed);
    expect(receipt.localDispositionReason, 'user_declined');
    expect(receipt.relayDisposition, isNull);

    final confirmed = await repository.confirmMediaAcknowledgement(
      committed.fence,
      1,
      acknowledgements,
    );

    expect(confirmed.acknowledgedCursor, 1);
    expect(confirmed.pendingAckCursor, isNull);
    expect(await contents(), isEmpty);
    expect(await db.select(db.hermesMessageBindings).get(), isEmpty);
    // The ACK forgets the receipt, so the vault frees the file's metadata.
    expect(await db.select(db.hermesMessageMedia).get(), isEmpty);
    await collectUnusedMedia();
    expect(await db.select(db.hermesMediaAssets).get(), isEmpty);

    // The relay replays the same event to a re-added device: it declines
    // again without bytes, and that ACK forgets it again.
    await adopt(_thirdGeneration, previous: _nextGeneration);
    final later = event(
      'relay-file',
      1,
      text: 'file caption',
      media: requiredMedia(_thirdGeneration, name: 'deleted-file.txt'),
    );
    final again = (await prepare(later))!;
    expect(again.userDeclined, isTrue);
    expect(again.asset.state, HermesMediaAssetState.staging);
    expect(await repository.finishMediaReceipt(again), isTrue);
    final recommitted = await replay([later.withMediaReceipt(again)]);
    expect(recommitted.recoveryState, HermesRecoveryState.normal);
    expect(await db.select(db.hermesMessageMedia).get(), hasLength(1));
    await repository.confirmMediaAcknowledgement(
      recommitted.fence,
      1,
      await repository.loadMediaAcknowledgements(recommitted.fence, 1),
    );
    expect(await db.select(db.hermesMessageMedia).get(), isEmpty);
    await collectUnusedMedia();
    expect(await db.select(db.hermesMediaAssets).get(), isEmpty);
  });

  test(
    'a delete that lands mid-download declines the file and the ACK passes',
    () async {
      await db
          .into(db.hermesMediaAssets)
          .insert(
            HermesMediaAssetsCompanion.insert(
              assetId: _asset,
              generation: 1,
              direction: HermesMessageDirection.outbound,
              kind: HermesMediaKind.document,
              mimeType: 'text/plain',
              displayName: 'a.txt',
              plaintextSize: const Value(3),
              plaintextSha256: const Value(_digest),
              localCiphertextSize: const Value(163),
              localCiphertextSha256: Value('cd' * 32),
              envelopeVersion: const Value(1),
              keyVersion: const Value(1),
              localName: '$_asset.uhm',
              state: HermesMediaAssetState.ready,
              createdAt: DateTime.now(),
              updatedAt: DateTime.now(),
            ),
          );
      final queued = await repository.queueMedia(
        conversationId: conversationId,
        asset: const HermesMediaAssetVersion(_asset, 1),
      );
      await db.customStatement(
        "UPDATE hermes_message_media SET relay_media_id='$_asset'",
      );
      final echo = event(
        queued.clientMessageId,
        1,
        text: '',
        direction: HermesMessageDirection.outbound,
        clientId: queued.clientMessageId,
        media: requiredMedia(_firstGeneration),
      );
      final work = (await prepare(echo))!;
      expect(work.userDeclined, isFalse);
      await repository.finishMediaReceipt(work, verified: work.asset);

      // The user deletes the visible message after its bytes were verified.
      await messages.deleteMessage(queued.localMessageId);
      final quarantined = <HermesRemoteEvent>[];
      final committed = await replay([
        echo.withMediaReceipt(work),
      ], quarantine: (event, error) async => quarantined.add(event));

      expect(quarantined, isEmpty);
      expect(committed.recoveryState, HermesRecoveryState.normal);
      expect(committed.pendingAckCursor, 1);
      final receipt = await (db.select(
        db.hermesMessageMedia,
      )..where((row) => row.id.equals(work.id))).getSingle();
      expect(receipt.messageBindingId, isNull);
      expect(receipt.localDisposition, HermesMediaLocalDisposition.failed);
      expect(receipt.localDispositionReason, 'user_declined');
      // Until the ACK the receipt still pins the downloaded file.
      final stored = File('${(await collectUnusedMedia()).path}/$_asset.uhm');
      await stored.writeAsBytes(const [1, 2, 3]);
      expect(await db.select(db.hermesMediaAssets).get(), hasLength(1));
      final acknowledgements = await repository.loadMediaAcknowledgements(
        committed.fence,
        1,
      );
      final confirmed = await repository.confirmMediaAcknowledgement(
        committed.fence,
        1,
        acknowledgements,
      );
      expect(confirmed.acknowledgedCursor, 1);
      expect(await contents(), isEmpty);
      expect(
        (await tombstones()).single.relayMessageId,
        queued.clientMessageId,
      );
      // The downloaded file is no longer referenced, so the vault frees its
      // row and its bytes.
      expect(await db.select(db.hermesMessageMedia).get(), isEmpty);
      await collectUnusedMedia();
      expect(await db.select(db.hermesMediaAssets).get(), isEmpty);
      expect(await stored.exists(), isFalse);
    },
  );
}
