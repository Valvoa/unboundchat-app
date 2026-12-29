// SPDX-License-Identifier: MIT
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/models/data/providers/recent_agents_provider.dart';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show HermesGatewayAvailability;
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_send_provider.dart';
import 'package:unboundchat/features/hermes/hermes_transfer_queue.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';

import '../../../helpers/hermes_send_fixture.dart';
import '../../../helpers/test_database.dart';

void main() {
  // Legacy fixtures have no paired gateways in the protected mode store.
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late ProviderContainer container;
  late HermesSendFixture fixture;
  late int conversationId;
  late bool callerCurrent;
  late int refreshes;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = createTestDatabase();
    repository = DriftHermesMessengerRepository(db);
    fixture = HermesSendFixture();
    conversationId = (await repository.bindChannel(
      gatewayId: 'gateway',
      localDeviceId: hermesSendDeviceId,
      channelId: 'channel',
      displayName: 'Stock',
    )).conversationId;
    await adoptHermesRecipient(repository, 'gateway');
    callerCurrent = true;
    refreshes = 0;
    container = ProviderContainer(
      overrides: [
        ...fixture.overrides,
        networkStatusProvider.overrideWithValue(NetworkStatus.offline),
        connectivityRefreshProvider.overrideWithValue(() => refreshes++),
        databaseProvider.overrideWithValue(db),
        hermesMessengerRepositoryProvider.overrideWithValue(repository),
        hermesRecoveryRepositoryProvider.overrideWithValue(repository),
      ],
    );
  });
  tearDown(() async {
    container.dispose();
    fixture.dispose();
    await db.close();
  });
  test('conversation capability retains the overridden database owner', () {
    expect(
      container.read(hermesMessengerConversationsProvider),
      same(repository),
    );
  });
  Future<HermesForegroundSend> prepare() => prepareHermesSend(
    container,
    conversationId,
    callerIsCurrent: () => callerCurrent,
  );

  test(
    'offline send reprobes and queues on the working transport authority',
    () async {
      final send = await prepare();
      await send.queue(
        () => repository.queueText(
          conversationId: conversationId,
          text: 'test send',
        ),
      );
      expect(refreshes, 1);
      expect(await db.select(db.hermesOutboxItems).get(), hasLength(1));
    },
  );

  test(
    'first photo and caption share one chat and failure leaves no empty chat',
    () async {
      await db
          .update(db.hermesGatewayAccounts)
          .write(
            const HermesGatewayAccountsCompanion(
              availability: Value(HermesGatewayAvailability.available),
            ),
          );
      repository.setConversationAdmission(
        'gateway',
        const HermesConversationGatewayAdmission(
          deviceGeneration: hermesSendDeviceGeneration,
          capabilityRevision: 1,
          rootChannelIds: [hermesSendDeviceId],
        ),
      );
      final before = await db.select(db.conversations).get();
      const version = HermesMediaAssetVersion(
        'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
        1,
      );
      const asset = HermesStoredMedia(
        version: version,
        direction: HermesMessageDirection.outbound,
        kind: HermesMediaKind.image,
        mimeType: 'image/png',
        displayName: 'Synthetic.png',
        state: HermesMediaAssetState.ready,
        size: 3,
        sha256: null,
        ciphertextSize: null,
        ciphertextSha256: null,
      );
      Future<int> send(int? id) => sendHermesDraftMessage(
        container,
        'gateway',
        id,
        asset,
        'Photo caption',
        () => callerCurrent,
      );
      await expectLater(
        send(null),
        throwsA(isA<HermesMediaUnavailableException>()),
      );
      expect(await db.select(db.conversations).get(), before);
      expect(await db.select(db.hermesOutboxItems).get(), isEmpty);
      await db
          .into(db.hermesMediaAssets)
          .insert(
            HermesMediaAssetsCompanion.insert(
              assetId: version.assetId,
              generation: 1,
              direction: HermesMessageDirection.outbound,
              kind: HermesMediaKind.image,
              mimeType: 'image/png',
              displayName: 'Synthetic.png',
              plaintextSize: const Value(3),
              plaintextSha256: Value('ab' * 32),
              localName: '${version.assetId}.uhm',
              localCiphertextSize: const Value(163),
              localCiphertextSha256: Value('cd' * 32),
              envelopeVersion: const Value(1),
              keyVersion: const Value(1),
              state: HermesMediaAssetState.ready,
              createdAt: DateTime.now(),
              updatedAt: DateTime.now(),
            ),
          );
      expect(container.read(pickerRecentAgentsProvider), isEmpty);
      final created = await send(null);
      expect(container.read(pickerRecentAgentsProvider), ['gateway']);
      expect(await send(created), created);
      expect(
        (await db.select(db.conversations).get()).length,
        before.length + 1,
      );
      expect(await db.select(db.hermesMessageMedia).get(), hasLength(2));
      expect(
        (await db.select(db.messages).get()).every(
          (m) => m.conversationId == created,
        ),
        isTrue,
      );
      callerCurrent = false;
      await expectLater(
        send(created),
        throwsA(isA<HermesMessengerException>()),
      );
      expect(await db.select(db.hermesMessageMedia).get(), hasLength(2));
    },
  );

  test('stock gateway needs no provider consent or HTTP metadata', () async {
    final owner = await prepare();
    await owner.queue(
      () => repository.queueText(
        conversationId: conversationId,
        text: 'stock text',
      ),
    );
    expect((await db.select(db.messages).getSingle()).requestMetadata, isNull);
  });
  test(
    'original caller must still be current before queue or dispatch',
    () async {
      final owner = await prepare();
      callerCurrent = false;
      var calls = 0;
      await expectLater(
        owner.queue(() async => calls++),
        throwsA(isA<HermesMessengerException>()),
      );
      await expectLater(
        owner.dispatch(() async {
          calls++;
        }),
        throwsA(isA<HermesMessengerException>()),
      );
      expect(calls, 0);
    },
  );
  test(
    'queue is admitted once and its settlement keeps the original account after newer UI intent',
    () async {
      final owner = await prepare();
      final entered = Completer<void>();
      final release = Completer<void>();
      final work = owner.queue(() async {
        entered.complete();
        await release.future;
        HermesQueueTransferOwner.capture()!.requireRoute(
          'gateway',
          'channel',
          hermesSendDeviceId,
          hermesSendDeviceGeneration,
        );
        return 7;
      });
      await entered.future;
      callerCurrent = false;
      release.complete();
      expect(await work, 7);
      await expectLater(owner.queue(() async => 8), throwsStateError);
    },
  );
  test('a held admitted queue cannot follow a changed channel', () async {
    final owner = await prepare();
    final entered = Completer<void>();
    final release = Completer<void>();
    final work = owner.queue(() async {
      entered.complete();
      await release.future;
      return repository.queueText(
        conversationId: conversationId,
        text: 'Original route',
      );
    });
    await entered.future;
    await db
        .update(db.hermesChannelBindings)
        .write(const HermesChannelBindingsCompanion(channelId: Value('other')));
    final rejected = expectLater(work, throwsStateError);
    release.complete();
    await rejected;
    expect(await db.select(db.messages).get(), isEmpty);
  });
  test(
    'a held admitted queue cannot follow a retired device generation',
    () async {
      final owner = await prepare();
      final entered = Completer<void>();
      final release = Completer<void>();
      final work = owner.queue(() async {
        entered.complete();
        await release.future;
        return repository.queueText(
          conversationId: conversationId,
          text: 'Original recipient',
        );
      });
      await entered.future;
      await db
          .update(db.hermesGatewayAccounts)
          .write(
            const HermesGatewayAccountsCompanion(
              deviceGeneration: Value('33333333-3333-4333-8333-333333333333'),
            ),
          );
      final rejected = expectLater(work, throwsStateError);
      release.complete();
      await rejected;
      expect(await db.select(db.messages).get(), isEmpty);
    },
  );
  test(
    'closed partition blocks preparation and same-account reopening retires a held send',
    () async {
      final owner = await prepare();
      final barrier = container.read(localDataWorkAdmissionBarrierProvider);
      final identity = container.read(localDataIdentityProvider);
      await barrier.closeAndWait();
      await expectLater(prepare(), throwsA(isA<HermesMessengerException>()));
      barrier.open(identity);
      await expectLater(
        owner.queue(() async => 1),
        throwsA(isA<HermesMessengerException>()),
      );
      expect(await db.select(db.messages).get(), isEmpty);
    },
  );

  test('account A-B-A fences an already admitted queue', () async {
    final owner = await prepare();
    final identityA = container.read(localDataIdentityProvider);
    final entered = Completer<void>();
    final release = Completer<void>();
    final work = owner.queue(() async {
      entered.complete();
      await release.future;
      return repository.queueText(conversationId: conversationId, text: 'old');
    });
    await entered.future;
    final notifier = container.read(localDataIdentityProvider.notifier);
    notifier.setForTesting(LocalDataIdentity.authenticated('other'));
    container.read(hermesAccountAuthorityProvider);
    notifier.setForTesting(identityA);
    container.read(hermesAccountAuthorityProvider);
    final rejected = expectLater(
      work,
      throwsA(isA<HermesMessengerException>()),
    );
    release.complete();
    await rejected;
    expect(await db.select(db.messages).get(), isEmpty);
  });

  test('changed account fences an already admitted queue settlement', () async {
    final owner = await prepare();
    final entered = Completer<void>();
    final release = Completer<void>();
    final work = owner.queue(() async {
      entered.complete();
      await release.future;
      HermesQueueTransferOwner.capture()!.requireRoute(
        'gateway',
        'channel',
        hermesSendDeviceId,
        hermesSendDeviceGeneration,
      );
    });
    final rejected = expectLater(
      work,
      throwsA(isA<HermesMessengerException>()),
    );
    await entered.future;
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('other'));
    release.complete();
    await rejected;
  });
  test(
    'changed conversation route is rechecked before dispatch admission',
    () async {
      final owner = await prepare();
      await db
          .update(db.hermesChannelBindings)
          .write(
            const HermesChannelBindingsCompanion(channelId: Value('other')),
          );
      await expectLater(
        owner.queue(() async => 1),
        throwsA(isA<HermesMessengerException>()),
      );
    },
  );
  test(
    'retired device generation is rechecked before queue admission',
    () async {
      final owner = await prepare();
      await db
          .update(db.hermesGatewayAccounts)
          .write(
            const HermesGatewayAccountsCompanion(
              deviceGeneration: Value('33333333-3333-4333-8333-333333333333'),
            ),
          );
      await expectLater(
        owner.queue(() async => 1),
        throwsA(isA<HermesMessengerException>()),
      );
    },
  );
}
