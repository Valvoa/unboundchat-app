// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/supabase_providers.dart'
    show currentUserProvider;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show MessageRole;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/shared/widgets/pending_identity_action_resumer.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/logging/failure_diagnostics.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart'
    show EntitlementDecision;
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    show Argon2idParameters;
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_secure_storage_service.dart';
import '../../../helpers/sync_fixtures.dart';

const _owner = 'fixture-user';
const _email = 'fixture@anon.unboundchat.app';
const _pending = 'sync_pending_encryption_identity';
const _initialize = 'initialize_own_sync_encryption_v3';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeSyncServer server;
  late _Device a;
  late _Device b;
  setUp(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    server = FakeSyncServer.entitled();
    a = _Device(server);
    b = _Device(server);
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  Future<void> failedFirstWrite() async {
    await a.stage();
    a.adapter.beforeRpc = (rpc) {
      if (rpc == _initialize) throw const SocketException('offline');
    };
    await expectLater(a.resume(), throwsA(isA<FailureDiagnostic>()));
    a.adapter.beforeRpc = null;
    expect(a.slots[_pending], isNotNull);
    expect(await a.auth.getStoredSalt(), isNull);
  }

  Future<void> queueChat() async {
    final chats = ConversationRepositoryImpl(a.db, a.queue, a.sync);
    final chat = await chats.createConversation(title: 'Pending chat');
    await MessageRepositoryImpl(a.db, a.queue).createMessage(
      conversationId: chat.id,
      content: 'Queued message',
      role: MessageRole.user,
    );
    expect(await a.queue.getPendingCount(), greaterThan(0));
  }

  testWidgets(
    'a different server salt allows sign-out and passphrase entry without losing the queue',
    (tester) async {
      late _Device signedIn;
      await tester.runAsync(() async {
        await queueChat();
        final count = await a.queue.getPendingCount();
        await failedFirstWrite();
        await b.stage(otherKey: true, otherSalt: true);
        expect(await b.resume(), isTrue);
        final restarted = _Device(server, previous: a);
        await expectLater(
          restarted.resume(),
          throwsA(isA<FailureDiagnostic>()),
        );
        expect(restarted.setup, isNull);
        expect(restarted.slots[_pending], isNotNull);
        await restarted.auth.signOut();
        await restarted.queue.clearSyncState();
        expect(restarted.slots[_pending], isNull);
        expect(await restarted.queue.getPendingCount(), count);
        expect(
          (await restarted.db.select(restarted.db.conversations).getSingle())
              .title,
          'Pending chat',
        );
        expect(
          (await restarted.db.select(restarted.db.messages).getSingle())
              .content,
          'Queued message',
        );
        // The fake server expires the shared session on sign-out.
        await restarted.adapter.client.refreshSession();
        signedIn = _Device(server, previous: restarted);
      });
      expect(tester.takeException(), isNull);
      late WidgetRef ref;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: signedIn.container,
          child: Consumer(
            builder: (_, widgetRef, _) {
              ref = widgetRef;
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      await tester.runAsync(
        () => installRecoveredSyncKey(
          ref.context,
          ref,
          operation: 'enableSync',
          email: _email,
          password: kTestSyncPassphrase,
          salt: Uint8List.fromList(List.filled(16, 7)),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(signedIn.setup, isNull);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: signedIn.container,
          child: const MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: SyncSettingsScreen(),
          ),
        ),
      );
      final dialog = find.byType(SyncPassphraseDialog);
      // The restarted auth session and its streams live in the real async zone.
      for (var i = 0; i < 25 && dialog.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(dialog, findsOneWidget);
      final prompt = tester.widget<SyncPassphraseDialog>(dialog);
      expect(prompt.isNewUser, isFalse);
      expect(prompt.isPendingIdentityRetry, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final race in [false, true]) {
    test('word setup adopts the verified peer identity, race=$race', () async {
      await queueChat();
      await b.stage();
      if (race) {
        await a.stage();
        final entered = Completer<void>();
        final release = Completer<void>();
        a.adapter.beforeRpc = (rpc) async {
          if (rpc != _initialize) return;
          entered.complete();
          await release.future;
        };
        final losing = expectLater(
          a.resume(),
          throwsA(isA<FailureDiagnostic>()),
        );
        await entered.future;
        try {
          expect(await b.resume(), isTrue);
        } finally {
          release.complete();
        }
        await losing;
        a.adapter.beforeRpc = null;
      } else {
        await failedFirstWrite();
        expect(await b.resume(), isTrue);
      }
      final peer = await b.auth.getVerifier();
      expect(peer, isNotNull);
      final local = await a.auth.getPendingEncryptionIdentity();
      expect(local!.salt, await b.auth.getStoredSalt());
      expect(local.verifierNonce, isNot(peer!.nonce));
      expect(await a.resume(), isTrue);
      expect(await a.auth.getVerifier(), peer);
      expect(a.slots[_pending], isNull);
      expect(a.setup, isNull);
      await a.container.read(hasPendingSyncEncryptionIdentityProvider.future);
      expect(a.container.read(isSyncReadyProvider), isTrue);
      // Keep realtime from starting a competing pull on the receiving device.
      await b.sync.unsubscribeFromRealtime();
      await a.syncOk();
      expect(await a.queue.getPendingCount(), 0);
      await b.syncOk();
      expect(
        (await b.db.select(b.db.messages).getSingle()).content,
        'Queued message',
      );
      expect(
        (await b.db.select(b.db.conversations).getSingle()).title,
        'Pending chat',
      );
    });
  }

  test('interrupted local adoption can finish on the next attempt', () async {
    await failedFirstWrite();
    await b.stage();
    expect(await b.resume(), isTrue);
    a.interruptDeletion = true;
    await expectLater(a.resume(), throwsA(isA<FailureDiagnostic>()));
    expect(a.slots['sync_encryption_salt'], isNotNull);
    expect(a.slots[_pending], isNotNull);
    expect(a.setup, isNotNull);
    a.interruptDeletion = false;
    expect(await a.resume(), isTrue);
    expect(a.slots[_pending], isNull);
    expect(a.setup, isNull);
  });

  for (final reason in [
    'wrong key',
    'different salt',
    'account changed',
    'generation changed',
  ]) {
    test('word setup preserves the local proposal on $reason', () async {
      await failedFirstWrite();
      await b.stage(
        otherKey: reason == 'wrong key',
        otherSalt: reason == 'different salt',
      );
      expect(await b.resume(), isTrue);
      final pending = a.slots[_pending];
      final verifier = await b.auth.getVerifier();
      if (reason == 'account changed') {
        var reads = 0;
        a.adapter.beforeSelect = (table) {
          if (table == 'user_sync_profiles' && ++reads == 2) {
            a.owner = 'successor';
          }
        };
      }
      if (reason == 'generation changed') {
        final client = b.adapter.client;
        final previous = await client.readProfile();
        await b.sync.unsubscribeFromRealtime();
        await client.wipeAllSyncData();
        await client.writeProfile(previous!);
        expect(client.resetGeneration, 1);
      }
      await expectLater(a.resume(), throwsA(isA<FailureDiagnostic>()));
      expect(a.slots[_pending], pending);
      expect(a.setup, reason == 'different salt' ? isNull : isNotNull);
      expect(await b.auth.getVerifier(), verifier);
      if (reason == 'account changed') expect(a.owner, 'successor');
      expect(a.slots['sync_enabled'], isNot('true'));
    });
  }
}

final class _Device {
  _Device(FakeSyncServer server, {_Device? previous}) {
    db =
        previous?.db ??
        AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: LocalDataIdentity.authenticated(_owner),
        );
    slots = previous?.slots ?? {};
    setup = previous?.setup;
    final storage = MockSecureStorageService();
    when(storage.exportAllApiKeys).thenAnswer((_) async => {});
    when(() => storage.localDataIdentity).thenReturn(db.localDataIdentity);
    when(
      () => storage.read(any()),
    ).thenAnswer((call) async => slots[call.positionalArguments.single]);
    when(() => storage.write(any(), any())).thenAnswer((call) async {
      slots[call.positionalArguments.first as String] =
          call.positionalArguments.last as String;
    });
    when(() => storage.delete(any())).thenAnswer((call) async {
      if (interruptDeletion && call.positionalArguments.single == _pending) {
        throw StateError('interrupted before local acknowledgement');
      }
      slots.remove(call.positionalArguments.single);
    });
    when(() => storage.writePendingAnonymousAccountSetup(any())).thenAnswer((
      call,
    ) async {
      setup = call.positionalArguments.single as String;
    });
    when(
      storage.readPendingAnonymousAccountSetup,
    ).thenAnswer((_) async => setup);
    when(
      storage.deletePendingAnonymousAccountSetup,
    ).thenAnswer((_) async => setup = null);
    adapter = FakeSupabaseAdapter(
      server.newClient(userId: _owner),
      userEmail: _email,
    );
    final guard = SyncIdentityGuard(
      identity: db.localDataIdentity,
      currentSupabaseUserId: () => owner,
    );
    auth = SyncAuthService(
      supabaseClient: adapter,
      secureStorage: storage,
      ownershipGuard: guard,
      deviceSessionProbe: () async => true,
      deviceRegistration: () async {},
    );
    container = ProviderContainer(
      overrides: [
        syncAuthProvider.overrideWithValue(auth),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        currentUserProvider.overrideWith((_) => auth.currentUser),
        hasSyncSaltProvider.overrideWith(
          (_) async => await auth.getStoredSalt() != null,
        ),
        syncQueueManagerProvider.overrideWithValue(queue),
        secureStorageProvider.overrideWithValue(storage),
        syncEncryptionProvider.overrideWith(
          () => SyncEncryptionService(
            secureStorage: storage,
            argon2idParameters: const Argon2idParameters(
              memoryKiB: 64,
              iterations: 1,
              parallelism: 1,
            ),
          ),
        ),
        syncServiceProvider.overrideWith((_) => sync),
        apiKeySyncServiceProvider.overrideWith(
          (ref) => ApiKeySyncService(
            encryption: ref.read(syncEncryptionProvider.notifier),
            auth: auth,
            storage: storage,
            supabase: adapter,
          ),
        ),
      ],
    );
    sync = SyncService(
      consentStorage: storage,
      db: db,
      encryption: container.read(syncEncryptionProvider.notifier),
      auth: auth,
      queueManager: queue,
      batteryService: BatteryService(),
      healthMonitor: SyncHealthMonitor(),
      sentry: SentryService(analytics: AnalyticsService()),
      supabase: adapter,
      ownershipGuard: guard,
      syncWriteAccess: () => EntitlementDecision.granted,
    );
    // Own the first cycle so the test can await the push and the peer's pull.
    container.read(globalSyncLockProvider.notifier).state = true;
    addTearDown(() async {
      await sync.unsubscribeFromRealtime();
      sync.dispose();
      container.dispose();
      await auth.dispose();
      await (adapter.auth as dynamic).dispose();
      if (previous == null) await db.close();
    });
  }

  late final AppDatabase db;
  late final Map<String, String> slots;
  bool interruptDeletion = false;
  String? setup;
  String owner = _owner;
  late final FakeSupabaseAdapter adapter;
  late final SyncAuthService auth;
  late final ProviderContainer container;
  late final SyncService sync;
  late final queue = SyncQueueManager(db);

  Future<void> stage({bool otherKey = false, bool otherSalt = false}) =>
      container
          .read(settingsSyncControllerProvider)
          .stagePendingAnonymousEncryptionSetup(
            email: _email,
            password: otherKey ? 'different-fixture' : kTestSyncPassphrase,
            salt: Uint8List.fromList(List.filled(16, otherSalt ? 8 : 7)),
            syncChosen: true,
          );

  Future<bool> resume() => container
      .read(settingsSyncControllerProvider)
      .resumePendingAnonymousEncryptionSetup();

  Future<void> syncOk() async {
    final result = await sync.sync();
    expect(result.success, isTrue, reason: result.error);
  }
}
