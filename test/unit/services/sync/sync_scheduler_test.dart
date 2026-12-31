// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/supabase_connectivity_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_scheduler.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_switch_on.dart';

class _MockSupabaseConnectivityService extends Mock
    implements SupabaseConnectivityService {}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  testWidgets(
    'a hung device probe in a timer keeps sync and realtime work alive',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final adapter = FakeSupabaseAdapter(
        FakeSyncServer.entitled().newClient(userId: 'probe-owner'),
      );
      final storage = MockSecureStorageService();
      when(() => storage.read(any())).thenAnswer((_) async => null);
      final auth = SyncAuthService(
        supabaseClient: adapter,
        secureStorage: storage,
        timeouts: const SyncTimeouts(read: Duration(milliseconds: 5)),
        deviceSessionProbe: () => Completer<bool>().future,
      );
      final service = MockSyncService();
      final connectivity = _MockSupabaseConnectivityService();
      when(
        () => connectivity.isSupabaseReachable(),
      ).thenAnswer((_) async => true);
      when(
        () => service.subscribeToRealtimeUpdates(),
      ).thenAnswer((_) async => true);
      when(() => service.sync()).thenAnswer(
        (_) async => SyncResult.failure(SyncBlockReason.entitlementUnverified),
      );
      final container = ProviderContainer(
        overrides: [
          isSyncReadyProvider.overrideWithValue(true),
          syncAccessProvider.overrideWithValue(true),
          syncAuthProvider.overrideWithValue(auth),
          syncServiceProvider.overrideWithValue(service),
          supabaseConnectivityProvider.overrideWithValue(connectivity),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(auth.dispose);
      final scheduler = container.read(syncSchedulerProvider);
      scheduler.startPeriodicSyncForTesting();
      Timer(Duration.zero, () => unawaited(scheduler.triggerSyncForTesting()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 10));
      await tester.pump();
      verify(() => service.subscribeToRealtimeUpdates()).called(1);
      verify(() => service.sync()).called(1);
      expect(scheduler.hasActivePeriodicTimer, isTrue);
      expect(tester.takeException(), isNull);
      scheduler.dispose();
      await tester.runAsync(auth.dispose);
      // Recovery now observes the connectivity monitor. Dispose its owning
      // container in fake time and drain probe cancellation/provider disposal
      // before testWidgets verifies that no timers remain.
      container.dispose();
      await tester.pump();
    },
  );

  test(
    'the periodic check starts a cycle after a finished 12-word setup',
    () async {
      SharedPreferences.setMockInitialValues({});
      final connectivity = _MockSupabaseConnectivityService();
      when(connectivity.isSupabaseReachable).thenAnswer((_) async => true);
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(database.close);
      final fixture = StagedAnonymousAccount(
        overrides: [
          databaseProvider.overrideWithValue(database),
          isSyncReadyProvider.overrideWithValue(true),
          syncAccessProvider.overrideWithValue(true),
          supabaseConnectivityProvider.overrideWithValue(connectivity),
        ],
      );
      final container = fixture.container;
      final sync = fixture.sync;
      final scheduler = container.read(syncSchedulerProvider);
      await scheduler.checkAndSyncForTesting();
      verifyNever(sync.sync);

      await fixture.controller.resumePendingAnonymousEncryptionSetup();
      await pumpEventQueue();
      clearInteractions(sync);
      when(fixture.auth.ensureValidToken).thenAnswer((_) async => true);
      await scheduler.checkAndSyncForTesting();

      verify(sync.sync).called(1);
    },
  );

  test(
    'attachment preference read is discarded after an account switch',
    () async {
      final auth = MockSyncAuthService();
      final syncService = MockSyncService();
      final read = Completer<bool>();
      when(
        () => auth.getAttachmentSyncEnabled(),
      ).thenAnswer((_) => read.future);
      final container = ProviderContainer(
        overrides: [
          syncAuthProvider.overrideWithValue(auth),
          syncServiceProvider.overrideWithValue(syncService),
        ],
      );
      addTearDown(container.dispose);
      final identityNotifier = container.read(
        localDataIdentityProvider.notifier,
      );
      identityNotifier.setForTesting(
        LocalDataIdentity.authenticated('account-a'),
      );
      final scheduler = container.read(syncSchedulerProvider);

      final load = scheduler.loadAttachmentSyncSetting();
      identityNotifier.setForTesting(
        LocalDataIdentity.authenticated('account-b'),
      );
      read.complete(true);
      await load;

      expect(container.read(attachmentSyncEnabledProvider), isFalse);
      verifyNever(() => syncService.setAttachmentSyncEnabled(any()));
    },
  );

  for (final reason in [
    SyncBlockReason.entitlementUnverified,
    SyncBlockReason.writesPaused,
    SyncBlockReason.serverWriteDenied,
  ]) {
    test('manual $reason result keeps the periodic timer active', () async {
      final syncService = MockSyncService();
      final connectivity = _MockSupabaseConnectivityService();
      when(
        () => connectivity.isSupabaseReachable(),
      ).thenAnswer((_) async => true);
      when(
        () => syncService.sync(),
      ).thenAnswer((_) async => SyncResult.failure(reason));
      final container = ProviderContainer(
        overrides: [
          isSyncReadyProvider.overrideWithValue(true),
          syncAccessProvider.overrideWithValue(true),
          supabaseConnectivityProvider.overrideWithValue(connectivity),
          syncServiceProvider.overrideWithValue(syncService),
        ],
      );
      addTearDown(container.dispose);
      final scheduler = container.read(syncSchedulerProvider);
      scheduler.startPeriodicSyncForTesting();
      expect(scheduler.hasActivePeriodicTimer, isTrue);

      final result = await scheduler.syncNow();

      expect(result.error, reason);
      expect(scheduler.hasActivePeriodicTimer, isTrue);
    });
  }

  test(
    'only confirmed subscription denial cancels the periodic timer',
    () async {
      final syncService = MockSyncService();
      final connectivity = _MockSupabaseConnectivityService();
      when(
        () => connectivity.isSupabaseReachable(),
      ).thenAnswer((_) async => true);
      when(() => syncService.sync()).thenAnswer(
        (_) async =>
            SyncResult.failureForReason(SyncStatusReason.subscriptionRequired),
      );
      final container = ProviderContainer(
        overrides: [
          isSyncReadyProvider.overrideWithValue(true),
          syncAccessProvider.overrideWithValue(true),
          supabaseConnectivityProvider.overrideWithValue(connectivity),
          syncServiceProvider.overrideWithValue(syncService),
        ],
      );
      addTearDown(container.dispose);
      final scheduler = container.read(syncSchedulerProvider);
      scheduler.startPeriodicSyncForTesting();
      expect(scheduler.hasActivePeriodicTimer, isTrue);

      final result = await scheduler.syncNow();

      expect(result.reason, SyncStatusReason.subscriptionRequired);
      expect(scheduler.hasActivePeriodicTimer, isFalse);
    },
  );

  test('revoked token recovery bypasses normal relay-aware sign-out', () async {
    final auth = MockSyncAuthService();
    final syncService = MockSyncService();
    final connectivity = _MockSupabaseConnectivityService();
    when(
      () => connectivity.isSupabaseReachable(),
    ).thenAnswer((_) async => true);
    when(() => syncService.sync()).thenThrow(
      const AuthApiException(
        'Refresh token is gone',
        statusCode: '400',
        code: 'refresh_token_not_found',
      ),
    );
    when(() => auth.handleRevokedSession()).thenAnswer((_) async {});
    final container = ProviderContainer(
      overrides: [
        isSyncReadyProvider.overrideWithValue(true),
        syncAccessProvider.overrideWithValue(true),
        supabaseConnectivityProvider.overrideWithValue(connectivity),
        syncServiceProvider.overrideWithValue(syncService),
        syncAuthProvider.overrideWithValue(auth),
      ],
    );
    addTearDown(container.dispose);

    final result = await container.read(syncSchedulerProvider).syncNow();

    expect(result.success, isFalse);
    verify(() => auth.handleRevokedSession()).called(1);
    verifyNever(() => auth.signOut());
  });
}
