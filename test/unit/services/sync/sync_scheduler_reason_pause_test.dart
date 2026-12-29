// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/supabase_connectivity_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_scheduler.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/mock_services.dart';

class _MockSupabaseConnectivityService extends Mock
    implements SupabaseConnectivityService {}

final _online = StateProvider<bool>((ref) => true);

SyncResult _subscriptionDenial() {
  return SyncResult.failureForReason(SyncStatusReason.subscriptionRequired);
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  TestWidgetsFlutterBinding.ensureInitialized();
  test('a known offline result retries on foreground resume', () async {
    SharedPreferences.setMockInitialValues({});
    final service = MockSyncService();
    final auth = MockSyncAuthService();
    final connectivity = _MockSupabaseConnectivityService();
    var calls = 0;
    when(() => service.sync()).thenAnswer((_) async {
      calls++;
      return calls == 1
          ? SyncResult.failureForReason(SyncStatusReason.networkErrorWillRetry)
          : SyncResult.success();
    });
    when(
      () => service.subscribeToRealtimeUpdates(),
    ).thenAnswer((_) async => true);
    when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
    when(
      () => connectivity.isSupabaseReachable(),
    ).thenAnswer((_) async => true);
    final container = ProviderContainer(
      overrides: [
        isSyncReadyProvider.overrideWithValue(true),
        isOnlineProvider.overrideWithValue(true),
        syncAccessProvider.overrideWithValue(true),
        syncServiceProvider.overrideWithValue(service),
        syncAuthProvider.overrideWithValue(auth),
        supabaseConnectivityProvider.overrideWithValue(connectivity),
      ],
    );
    addTearDown(container.dispose);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final scheduler = container.read(syncSchedulerProvider);
    await scheduler.triggerSyncForTesting();
    expect(calls, 1);
    scheduler.didChangeAppLifecycleState(AppLifecycleState.resumed);
    for (var i = 0; i < 50 && calls < 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(calls, 2);
    expect(
      lines.any((line) => line.contains('trigger=resume_offline')),
      isTrue,
    );
  });

  test(
    'reachable no-progress retries grow, cap, and reset on fresh work',
    () async {
      SharedPreferences.setMockInitialValues({});
      var now = DateTime.utc(2026, 10, 10);
      final service = MockSyncService();
      final auth = MockSyncAuthService();
      final connectivity = _MockSupabaseConnectivityService();
      final changes =
          StreamController<({int revision, bool dataChanged})>.broadcast();
      addTearDown(changes.close);
      var calls = 0;
      var result = SyncResult(
        success: false,
        remainingPendingCount: 2,
        remainingWork: const SyncRemainingWork(
          localChanges: 2,
          serverCleanup: 3,
        ),
        reason: SyncStatusReason.pendingRetry,
      );
      when(() => service.sync()).thenAnswer((_) async {
        calls++;
        return result;
      });
      when(
        () => service.subscribeToRealtimeUpdates(),
      ).thenAnswer((_) async => true);
      when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
      when(
        () => connectivity.isSupabaseReachable(),
      ).thenAnswer((_) async => true);
      final container = ProviderContainer(
        overrides: [
          isSyncReadyProvider.overrideWithValue(true),
          isOnlineProvider.overrideWith((ref) => ref.watch(_online)),
          syncAccessProvider.overrideWithValue(true),
          syncServiceProvider.overrideWithValue(service),
          syncAuthProvider.overrideWithValue(auth),
          supabaseConnectivityProvider.overrideWithValue(connectivity),
          syncLocalChangeProvider.overrideWith((_) => changes.stream),
          syncSchedulerProvider.overrideWith((ref) {
            final scheduler = SyncScheduler(ref, now: () => now);
            ref.onDispose(scheduler.dispose);
            return scheduler;
          }),
        ],
      );
      addTearDown(container.dispose);
      final scheduler = container.read(syncSchedulerProvider);
      scheduler.startPeriodicSyncForTesting(observeLocalChanges: true);
      for (final seconds in [30, 60, 120, 240, 480, 900, 900, 900, 900, 900]) {
        await scheduler.triggerSyncForTesting();
        expect(scheduler.retryDelay, Duration(seconds: seconds));
        expect(scheduler.lastAttempt, now);
        final before = calls;
        now = now.add(Duration(seconds: seconds - 1));
        await scheduler.triggerSyncForTesting();
        expect(calls, before);
        now = now.add(const Duration(seconds: 1));
      }
      expect(calls, 10);
      expect(await scheduler.getLastSyncTime(), isNull);
      now = now.subtract(const Duration(seconds: 899));
      await scheduler.syncNow();
      expect(calls, 11);
      expect(scheduler.retryDelay, const Duration(seconds: 30));
      container.read(_online.notifier).state = false;
      container.read(isOnlineProvider);
      container.read(_online.notifier).state = true;
      container.read(isOnlineProvider);
      expect(scheduler.retryDelay, Duration.zero);
      await scheduler.triggerSyncForTesting();
      scheduler.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(scheduler.retryDelay, Duration.zero);
      await scheduler.triggerSyncForTesting();
      changes.add((revision: 1, dataChanged: true));
      await Future<void>.delayed(Duration.zero);
      expect(scheduler.retryDelay, Duration.zero);
      result = SyncResult(
        success: false,
        pushedCount: 1,
        remainingPendingCount: 1,
        reason: SyncStatusReason.pendingRetry,
      );
      await scheduler.triggerSyncForTesting();
      expect(scheduler.retryDelay, Duration.zero);
      expect(await scheduler.getLastSyncTime(), isNull);
      result = SyncResult.success();
      now = now.add(const Duration(seconds: 30));
      await scheduler.triggerSyncForTesting();
      expect(await scheduler.getLastSyncTime(), now);
      result = SyncResult(
        success: false,
        remainingPendingCount: 2,
        reason: SyncStatusReason.pendingRetry,
      );
      now = now.add(const Duration(seconds: 30));
      await scheduler.triggerSyncForTesting();
      now = now.add(const Duration(seconds: 30));
      await scheduler.triggerSyncForTesting();
      now = now.add(const Duration(seconds: 30));
      await scheduler.triggerSyncForTesting();
      expect(scheduler.retryDelay, const Duration(seconds: 60));
      final held = Completer<SyncResult>();
      when(() => service.sync()).thenAnswer((_) => held.future);
      now = now.add(const Duration(seconds: 60));
      final active = scheduler.triggerSyncForTesting();
      await Future<void>.delayed(Duration.zero);
      changes.add((revision: 2, dataChanged: false));
      await Future<void>.delayed(Duration.zero);
      expect(scheduler.retryDelay, const Duration(seconds: 60));
      changes.add((revision: 3, dataChanged: true));
      await Future<void>.delayed(Duration.zero);
      expect(scheduler.retryDelay, Duration.zero);
      held.complete(result);
      await active;
      expect(scheduler.retryDelay, const Duration(seconds: 30));
    },
  );

  test(
    'automatic pendingRetry keeps timer active and last-sync unchanged',
    () async {
      final previousSync = DateTime.utc(2026, 7, 30, 12);
      SharedPreferences.setMockInitialValues({
        'sync_last_sync_time': previousSync.toIso8601String(),
      });
      final syncService = MockSyncService();
      final auth = MockSyncAuthService();
      final connectivity = _MockSupabaseConnectivityService();
      when(
        () => connectivity.isSupabaseReachable(),
      ).thenAnswer((_) async => true);
      when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
      when(
        () => syncService.subscribeToRealtimeUpdates(),
      ).thenAnswer((_) async => true);
      when(() => syncService.sync()).thenAnswer(
        (_) async => SyncResult(
          success: false,
          reason: SyncStatusReason.pendingRetry,
          error: SyncStatusReason.pendingRetry.code,
          remainingPendingCount: 3,
        ),
      );
      final container = ProviderContainer(
        overrides: [
          isSyncReadyProvider.overrideWithValue(true),
          syncAccessProvider.overrideWithValue(true),
          supabaseConnectivityProvider.overrideWithValue(connectivity),
          syncAuthProvider.overrideWithValue(auth),
          syncServiceProvider.overrideWithValue(syncService),
        ],
      );
      addTearDown(container.dispose);
      final scheduler = container.read(syncSchedulerProvider);
      scheduler.startPeriodicSyncForTesting();

      await scheduler.triggerSyncForTesting();

      expect(scheduler.hasActivePeriodicTimer, isTrue);
      expect(await scheduler.getLastSyncTime(), previousSync);
    },
  );

  test('automatic sync pauses for a typed subscription denial', () async {
    final syncService = MockSyncService();
    final auth = MockSyncAuthService();
    final connectivity = _MockSupabaseConnectivityService();
    when(
      () => connectivity.isSupabaseReachable(),
    ).thenAnswer((_) async => true);
    when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
    when(
      () => syncService.subscribeToRealtimeUpdates(),
    ).thenAnswer((_) async => true);
    when(
      () => syncService.sync(),
    ).thenAnswer((_) async => _subscriptionDenial());
    final container = ProviderContainer(
      overrides: [
        isSyncReadyProvider.overrideWithValue(true),
        syncAccessProvider.overrideWithValue(true),
        supabaseConnectivityProvider.overrideWithValue(connectivity),
        syncAuthProvider.overrideWithValue(auth),
        syncServiceProvider.overrideWithValue(syncService),
      ],
    );
    addTearDown(container.dispose);
    final scheduler = container.read(syncSchedulerProvider);
    scheduler.startPeriodicSyncForTesting();
    expect(scheduler.hasActivePeriodicTimer, isTrue);

    await scheduler.triggerSyncForTesting();

    expect(scheduler.hasActivePeriodicTimer, isFalse);
  });

  test(
    'manual sync pauses for and preserves a typed subscription denial',
    () async {
      final syncService = MockSyncService();
      final connectivity = _MockSupabaseConnectivityService();
      when(
        () => connectivity.isSupabaseReachable(),
      ).thenAnswer((_) async => true);
      when(
        () => syncService.sync(),
      ).thenAnswer((_) async => _subscriptionDenial());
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

  test('quick push pauses for a typed subscription denial', () async {
    final syncService = MockSyncService();
    final queueManager = MockSyncQueueManager();
    final connectivity = _MockSupabaseConnectivityService();
    when(
      () => connectivity.isSupabaseReachable(),
    ).thenAnswer((_) async => true);
    when(() => queueManager.getPendingCount()).thenAnswer((_) async => 1);
    when(
      () => syncService.pushOnly(),
    ).thenAnswer((_) async => _subscriptionDenial());
    final container = ProviderContainer(
      overrides: [
        isSyncReadyProvider.overrideWithValue(true),
        syncAccessProvider.overrideWithValue(true),
        isOnlineProvider.overrideWithValue(true),
        supabaseConnectivityProvider.overrideWithValue(connectivity),
        syncQueueManagerProvider.overrideWithValue(queueManager),
        syncServiceProvider.overrideWithValue(syncService),
      ],
    );
    addTearDown(container.dispose);
    final scheduler = container.read(syncSchedulerProvider);
    scheduler.startPeriodicSyncForTesting();
    expect(scheduler.hasActivePeriodicTimer, isTrue);

    final triggered = await scheduler.quickPushSync();

    expect(triggered, isFalse);
    expect(scheduler.hasActivePeriodicTimer, isFalse);
  });
}
