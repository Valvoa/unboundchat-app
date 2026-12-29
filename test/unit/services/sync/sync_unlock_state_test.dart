// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/services/sync/sync_types.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/mock_secure_storage_service.dart';
import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final entry in <String?, SyncUnlockEnablement>{
    'true': SyncUnlockEnablement.enabled,
    'false': SyncUnlockEnablement.disabled,
    null: SyncUnlockEnablement.unset,
  }.entries) {
    test('stored consent ${entry.key} resolves through auth storage', () async {
      final storage = MockSecureStorageService();
      when(
        () => storage.read('sync_enabled'),
      ).thenAnswer((_) async => entry.key);
      final auth = SyncAuthService(
        secureStorage: storage,
        supabaseClient: FakeSupabaseAdapter(
          FakeSyncServer.entitled().newClient(userId: 'owner'),
        ),
      );
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(storage),
          syncAuthProvider.overrideWithValue(auth),
          syncAuthStateProvider.overrideWith((_) => const Stream.empty()),
        ],
      );
      addTearDown(auth.dispose);
      addTearDown(container.dispose);
      expect(
        await container.read(syncUnlockEnablementProvider.future),
        entry.value,
      );
      verify(() => storage.read('sync_enabled')).called(1);
    });
  }

  test('y7bpj S5 abandoned cloud probe does not backfill generation', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final client = FakeSyncServer.entitled().newClient(userId: 'owner');
    await client.writeProfile({
      'id': 'owner',
      'encryption_salt': 'active-salt',
      'is_deleted': false,
      'reset_generation': 0,
    });
    final storage = MockSecureStorageService();
    when(() => storage.read(any())).thenAnswer((_) async => null);
    var generationWrites = 0;
    when(() => storage.write('sync_reset_generation', any())).thenAnswer((
      _,
    ) async {
      generationWrites++;
    });
    final oldStarted = Completer<void>();
    final oldGeneration = Completer<String?>();
    final newStarted = Completer<void>();
    final newGeneration = Completer<String?>();
    when(() => storage.read('sync_reset_generation')).thenAnswer((_) {
      if (!oldStarted.isCompleted) {
        oldStarted.complete();
        return oldGeneration.future;
      }
      newStarted.complete();
      return newGeneration.future;
    });
    final auth = SyncAuthService(
      secureStorage: storage,
      supabaseClient: FakeSupabaseAdapter(client),
    );
    addTearDown(auth.dispose);
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(storage),
        syncAuthProvider.overrideWithValue(auth),
        syncAuthStateProvider.overrideWith((_) => const Stream.empty()),
        syncAccessDecisionProvider.overrideWithValue(
          EntitlementDecision.denied,
        ),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    addTearDown(container.dispose);
    final published = <SyncCloudAccountState>[];
    container.listen(syncCloudAccountStateProvider, (_, next) {
      if (next.hasValue) published.add(next.requireValue);
    });
    await oldStarted.future;
    container.invalidate(syncCloudAccountStateProvider);
    final replacement = container.read(syncCloudAccountStateProvider.future);
    await newStarted.future;
    oldGeneration.complete(null);
    await Future<void>.delayed(Duration.zero);

    expect(published, isEmpty);
    newGeneration.complete('0');
    expect(await replacement, SyncCloudAccountState.current);
    expect(published, [SyncCloudAccountState.current]);
    expect(
      generationWrites,
      0,
      reason: 'The abandoned probe wrote generation.',
    );
    expect(
      logs.where((line) => line.contains('event=sync.cloud_account.ok')).length,
      1,
    );
    final blocked = logs.where(
      (line) => line.contains('event=sync.cloud_account.blocked'),
    );
    expect(blocked.length, 1);
    expect(
      blocked.every(
        (line) =>
            line.contains('errorCode=sync_auth_cancelled') &&
            line.contains('reason=${LogOutcome.cancelled.name}'),
      ),
      isTrue,
    );
  });

  ProviderContainer createContainer({
    required bool authenticated,
    required Future<bool> Function() enabled,
    SyncUnlockEnablement enablement = SyncUnlockEnablement.enabled,
    required bool encryptionReady,
    required SyncKeyRestoreOutcome? restoreOutcome,
    required Future<SyncCloudAccountState> Function() cloudAccount,
    bool pendingIdentity = false,
    Future<bool> Function()? pendingIdentityLookup,
  }) {
    final container = ProviderContainer(
      overrides: [
        syncAccessDecisionProvider.overrideWithValue(
          EntitlementDecision.granted,
        ),
        isSyncAuthenticatedProvider.overrideWithValue(authenticated),
        syncEnabledProvider.overrideWith((_) => enabled()),
        syncUnlockEnablementProvider.overrideWith((_) async => enablement),
        isSyncEncryptionReadyProvider.overrideWithValue(encryptionReady),
        syncKeyRestoreOutcomeProvider.overrideWithValue(restoreOutcome),
        syncCloudAccountStateProvider.overrideWith((_) => cloudAccount()),
        hasPendingSyncEncryptionIdentityProvider.overrideWith(
          (_) => pendingIdentityLookup?.call() ?? Future.value(pendingIdentity),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<SyncUnlockState> resolve(ProviderContainer container) async {
    container.read(syncUnlockStateProvider);
    await container.read(syncEnabledProvider.future);
    await container.read(syncUnlockEnablementProvider.future);
    await container.read(syncCloudAccountStateProvider.future);
    await container.read(hasPendingSyncEncryptionIdentityProvider.future);
    return container.read(syncUnlockStateProvider);
  }

  test(
    'typed cloud state failure stays unverified, never setup or wiped',
    () async {
      final container = createContainer(
        authenticated: true,
        enabled: () async => true,
        encryptionReady: true,
        restoreOutcome: SyncKeyRestoreOutcome.restored,
        cloudAccount: () async => throw const SyncReasonException(
          SyncStatusReason.accountValidityCheckFailed,
        ),
      );
      container.read(syncUnlockStateProvider);
      await container.read(syncEnabledProvider.future);
      await container.read(syncUnlockEnablementProvider.future);
      container.read(syncCloudAccountStateProvider);
      await Future<void>.delayed(Duration.zero);
      expect(
        container.read(syncCloudAccountStateProvider).error,
        isA<SyncReasonException>(),
      );
      await container.read(syncEnabledProvider.future);
      await container.read(syncUnlockEnablementProvider.future);
      expect(
        container.read(syncUnlockStateProvider),
        const SyncUnlockState.unverified(),
      );
    },
  );

  testWidgets('temporary cloud proof retries slowly and recovers', (
    tester,
  ) async {
    var attempts = 0;
    final container = createContainer(
      authenticated: true,
      enabled: () async => true,
      encryptionReady: true,
      restoreOutcome: SyncKeyRestoreOutcome.restored,
      cloudAccount: () async {
        if (++attempts == 1) {
          throw const SyncReasonException(
            SyncStatusReason.accountValidityCheckFailed,
          );
        }
        return SyncCloudAccountState.current;
      },
    );
    container.listen(
      syncUnlockStateProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    await container.read(syncEnabledProvider.future);
    await container.read(syncUnlockEnablementProvider.future);
    container.read(syncUnlockStateProvider);
    await tester.pump();
    expect(
      container.read(syncUnlockStateProvider).status,
      SyncUnlockStatus.unverified,
    );
    await tester.pump(const Duration(seconds: 29));
    expect(attempts, 1);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(attempts, 2);
    expect(
      container.read(syncUnlockStateProvider),
      const SyncUnlockState.ready(),
    );
  });

  test(
    'owned reset requires recovery even with the retired key loaded',
    () async {
      var cloud = SyncCloudAccountState.ownedResetPending;
      final container = createContainer(
        authenticated: true,
        enabled: () async => true,
        encryptionReady: true,
        restoreOutcome: SyncKeyRestoreOutcome.restored,
        cloudAccount: () async => cloud,
      );
      final state = await resolve(container);
      expect(state.isUnlockRequired, isTrue);
      expect(state.reason?.name, 'ownedResetPending');

      cloud = SyncCloudAccountState.current;
      container.invalidate(syncCloudAccountStateProvider);
      expect(await resolve(container), const SyncUnlockState.ready());
    },
  );

  test('absent key material requires unlock for enabled account', () async {
    final container = createContainer(
      authenticated: true,
      enabled: () async => true,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
      cloudAccount: () async => SyncCloudAccountState.current,
    );

    expect(
      await resolve(container),
      const SyncUnlockState.unlockRequired(SyncUnlockReason.keyMaterialAbsent),
    );
  });

  test('unusable key material has a distinct unlock reason', () async {
    final container = createContainer(
      authenticated: true,
      enabled: () async => true,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.materialUnusable,
      cloudAccount: () async => SyncCloudAccountState.current,
    );

    expect(
      await resolve(container),
      const SyncUnlockState.unlockRequired(
        SyncUnlockReason.keyMaterialUnusable,
      ),
    );
  });

  test(
    'fresh-device unset flag still requires an existing account unlock',
    () async {
      final container = createContainer(
        authenticated: true,
        enabled: () async => false,
        enablement: SyncUnlockEnablement.unset,
        encryptionReady: false,
        restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
        cloudAccount: () async => SyncCloudAccountState.current,
      );

      expect(
        await resolve(container),
        const SyncUnlockState.unlockRequired(
          SyncUnlockReason.keyMaterialAbsent,
        ),
      );
    },
  );

  test(
    'authoritative new account does not require an old-key unlock',
    () async {
      final container = createContainer(
        authenticated: true,
        enabled: () async => false,
        enablement: SyncUnlockEnablement.unset,
        encryptionReady: false,
        restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
        cloudAccount: () async => SyncCloudAccountState.setupRequired,
      );

      final state = await resolve(container);

      expect(state, const SyncUnlockState.setupRequired());
      expect(state.isUnlockRequired, isFalse);
      expect(state.isSetupRequired, isTrue);
      expect(state.isReady, isFalse);
    },
  );

  test('new account pending identity keeps its retry route', () async {
    final container = createContainer(
      authenticated: true,
      enabled: () async => false,
      enablement: SyncUnlockEnablement.unset,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
      cloudAccount: () async => SyncCloudAccountState.setupRequired,
      pendingIdentity: true,
    );

    expect(
      await resolve(container),
      const SyncUnlockState.unlockRequired(
        SyncUnlockReason.pendingEncryptionIdentity,
      ),
    );
  });

  test('new account lookup error remains unverified', () async {
    final container = createContainer(
      authenticated: true,
      enabled: () async => false,
      enablement: SyncUnlockEnablement.unset,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
      cloudAccount: () async => throw StateError('cloud unavailable'),
    );

    container.read(syncUnlockStateProvider);
    await container.read(syncEnabledProvider.future);
    await container.read(syncUnlockEnablementProvider.future);
    // The future stays open through retries; its failed proof is observable.
    container.read(syncCloudAccountStateProvider);
    await container.pump();
    expect(
      container.read(syncCloudAccountStateProvider).error,
      isA<StateError>(),
    );

    expect(
      container.read(syncUnlockStateProvider),
      const SyncUnlockState.unverified(),
    );
  });

  test(
    'new account pending-identity lookup error remains unverified',
    () async {
      final container = createContainer(
        authenticated: true,
        enabled: () async => false,
        enablement: SyncUnlockEnablement.unset,
        encryptionReady: false,
        restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
        cloudAccount: () async => SyncCloudAccountState.setupRequired,
        pendingIdentityLookup: () async =>
            throw StateError('pending identity unavailable'),
      );

      container.read(syncUnlockStateProvider);
      await container.read(syncEnabledProvider.future);
      await container.read(syncUnlockEnablementProvider.future);
      await container.read(syncCloudAccountStateProvider.future);
      await expectLater(
        container.read(hasPendingSyncEncryptionIdentityProvider.future),
        throwsStateError,
      );

      expect(
        container.read(syncUnlockStateProvider),
        const SyncUnlockState.unverified(),
      );
    },
  );

  test('new account restore failure remains unverified', () async {
    final container = createContainer(
      authenticated: true,
      enabled: () async => false,
      enablement: SyncUnlockEnablement.unset,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.failed,
      cloudAccount: () async => SyncCloudAccountState.setupRequired,
    );

    expect(await resolve(container), const SyncUnlockState.unverified());
  });

  test('new account with a loaded local key remains unverified', () async {
    final container = createContainer(
      authenticated: true,
      enabled: () async => false,
      enablement: SyncUnlockEnablement.unset,
      encryptionReady: true,
      restoreOutcome: SyncKeyRestoreOutcome.alreadyLoaded,
      cloudAccount: () async => SyncCloudAccountState.setupRequired,
    );

    expect(await resolve(container), const SyncUnlockState.unverified());
  });

  test('explicit opt-out fences authoritative setup state', () async {
    final container = createContainer(
      authenticated: true,
      enabled: () async => false,
      enablement: SyncUnlockEnablement.disabled,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
      cloudAccount: () async => SyncCloudAccountState.setupRequired,
    );

    expect(
      await resolve(container),
      const SyncUnlockState.notApplicable(
        SyncUnlockNotApplicableReason.syncDisabled,
      ),
    );
  });

  test('remote generation mismatch takes precedence over absent key', () async {
    final container = createContainer(
      authenticated: true,
      enabled: () async => true,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
      cloudAccount: () async => SyncCloudAccountState.reauthenticationRequired,
    );

    expect(
      await resolve(container),
      const SyncUnlockState.unlockRequired(
        SyncUnlockReason.remoteGenerationReauthenticationRequired,
      ),
    );
  });

  test('initialized key is ready after inputs are verified', () async {
    final container = createContainer(
      authenticated: true,
      enabled: () async => true,
      encryptionReady: true,
      restoreOutcome: SyncKeyRestoreOutcome.alreadyLoaded,
      cloudAccount: () async => SyncCloudAccountState.current,
    );

    final state = await resolve(container);
    expect(state, const SyncUnlockState.ready());
    expect(state.isUnlockRequired, isFalse);
  });

  test('pending encryption identity is not reported ready', () async {
    final container = createContainer(
      authenticated: true,
      enabled: () async => true,
      encryptionReady: true,
      restoreOutcome: SyncKeyRestoreOutcome.alreadyLoaded,
      cloudAccount: () async => SyncCloudAccountState.current,
      pendingIdentity: true,
    );

    expect(
      await resolve(container),
      const SyncUnlockState.unlockRequired(
        SyncUnlockReason.pendingEncryptionIdentity,
      ),
    );
  });

  test('unauthenticated account is not applicable', () {
    final container = createContainer(
      authenticated: false,
      enabled: () async => true,
      enablement: SyncUnlockEnablement.unset,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
      cloudAccount: () async => SyncCloudAccountState.unauthenticated,
    );

    expect(
      container.read(syncUnlockStateProvider),
      const SyncUnlockState.notApplicable(
        SyncUnlockNotApplicableReason.notAuthenticated,
      ),
    );
  });

  test('resolving input is neither unlock required nor ready', () {
    final enabled = Completer<bool>();
    final container = createContainer(
      authenticated: true,
      enabled: () => enabled.future,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
      cloudAccount: () async => SyncCloudAccountState.current,
    );

    final state = container.read(syncUnlockStateProvider);
    expect(state, const SyncUnlockState.resolving());
    expect(state.isUnlockRequired, isFalse);
    expect(state.isReady, isFalse);
  });

  test('deliberately disabled sync is not a locked state', () async {
    final container = createContainer(
      authenticated: true,
      enabled: () async => false,
      enablement: SyncUnlockEnablement.disabled,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
      cloudAccount: () async => SyncCloudAccountState.current,
    );

    container.read(syncUnlockStateProvider);
    await container.read(syncEnabledProvider.future);
    final state = container.read(syncUnlockStateProvider);
    expect(
      state,
      const SyncUnlockState.notApplicable(
        SyncUnlockNotApplicableReason.syncDisabled,
      ),
    );
    expect(state.isUnlockRequired, isFalse);
  });

  test('cloud refresh does not reuse a retained existing identity', () async {
    final refreshed = Completer<SyncCloudAccountState>();
    var lookupCount = 0;
    final container = createContainer(
      authenticated: true,
      enabled: () async => false,
      enablement: SyncUnlockEnablement.unset,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
      cloudAccount: () {
        lookupCount++;
        return lookupCount == 1
            ? Future.value(SyncCloudAccountState.current)
            : refreshed.future;
      },
    );
    final subscription = container.listen(
      syncUnlockStateProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    expect(
      await resolve(container),
      const SyncUnlockState.unlockRequired(SyncUnlockReason.keyMaterialAbsent),
    );

    container.invalidate(syncCloudAccountStateProvider);
    await Future<void>.delayed(Duration.zero);

    final refreshing = container.read(syncCloudAccountStateProvider);
    expect(refreshing.isLoading, isTrue);
    expect(refreshing.hasValue, isTrue);
    expect(
      container.read(syncUnlockStateProvider),
      const SyncUnlockState.resolving(),
    );

    refreshed.complete(SyncCloudAccountState.setupRequired);
    await container.read(syncCloudAccountStateProvider.future);
    expect(
      container.read(syncUnlockStateProvider),
      const SyncUnlockState.setupRequired(),
    );
  });

  test('pending-identity refresh does not reuse retained false', () async {
    final refreshed = Completer<bool>();
    var lookupCount = 0;
    final container = createContainer(
      authenticated: true,
      enabled: () async => false,
      enablement: SyncUnlockEnablement.unset,
      encryptionReady: false,
      restoreOutcome: SyncKeyRestoreOutcome.materialAbsent,
      cloudAccount: () async => SyncCloudAccountState.setupRequired,
      pendingIdentityLookup: () {
        lookupCount++;
        return lookupCount == 1 ? Future.value(false) : refreshed.future;
      },
    );
    final subscription = container.listen(
      syncUnlockStateProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    expect(await resolve(container), const SyncUnlockState.setupRequired());

    container.invalidate(hasPendingSyncEncryptionIdentityProvider);
    await Future<void>.delayed(Duration.zero);

    final refreshing = container.read(hasPendingSyncEncryptionIdentityProvider);
    expect(refreshing.isLoading, isTrue);
    expect(refreshing.hasValue, isTrue);
    expect(
      container.read(syncUnlockStateProvider),
      const SyncUnlockState.resolving(),
    );

    refreshed.complete(false);
    await container.read(hasPendingSyncEncryptionIdentityProvider.future);
    expect(
      container.read(syncUnlockStateProvider),
      const SyncUnlockState.setupRequired(),
    );
  });
}
