// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/supabase_connectivity_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_scheduler.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/services/sync/sync_log.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/test_database.dart';

class _MockSupabaseConnectivityService extends Mock
    implements SupabaseConnectivityService {}

ProviderContainer _schedulerContainer({
  required SyncConflictCircuitBreaker breaker,
  required MockSyncService syncService,
  required MockSyncAuthService auth,
  required _MockSupabaseConnectivityService connectivity,
}) {
  return ProviderContainer(
    overrides: [
      syncConflictCircuitBreakerProvider.overrideWithValue(breaker),
      isSyncReadyProvider.overrideWithValue(true),
      syncAccessProvider.overrideWithValue(true),
      supabaseConnectivityProvider.overrideWithValue(connectivity),
      syncAuthProvider.overrideWithValue(auth),
      syncServiceProvider.overrideWithValue(syncService),
    ],
  );
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'ten conflicts open once and automatic scheduler cycles are refused',
    () async {
      final events = <LogEvent>[];
      final breaker = SyncConflictCircuitBreaker(
        now: () => DateTime.utc(2026, 8, 3, 12),
        eventObserver: events.add,
      );
      breaker.recordCycle(
        success: true,
        conflictCount: 10,
        runId: SyncLog.newRunId(),
      );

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
      ).thenAnswer((_) async => SyncResult.success(conflictCount: 10));
      final container = _schedulerContainer(
        breaker: breaker,
        syncService: syncService,
        auth: auth,
        connectivity: connectivity,
      );
      addTearDown(container.dispose);
      final scheduler = container.read(syncSchedulerProvider);

      await scheduler.triggerSyncForTesting();
      await scheduler.triggerSyncForTesting();

      expect(breaker.state, SyncConflictBreakerState.open);
      expect(breaker.activeCooldown, const Duration(minutes: 5));
      expect(
        events.where((event) => event == LogEvents.syncConflictBreakerDegraded),
        hasLength(1),
      );
      verifyNever(() => syncService.sync());
    },
  );

  test('a zero-conflict cycle resets the consecutive conflict streak', () {
    final breaker = SyncConflictCircuitBreaker();

    breaker.recordCycle(success: true, conflictCount: 1);
    breaker.recordCycle(success: true, conflictCount: 0);
    breaker.recordCycle(success: true, conflictCount: 1);
    breaker.recordCycle(success: true, conflictCount: 1);

    expect(breaker.state, SyncConflictBreakerState.closed);
    expect(breaker.consecutiveConflictCycles, 2);

    breaker.recordCycle(success: true, conflictCount: 1);

    expect(breaker.state, SyncConflictBreakerState.open);
  });

  test('cooldown doubles to sixty minutes and clean close resets it', () {
    var now = DateTime.utc(2026, 8, 3, 12);
    final breaker = SyncConflictCircuitBreaker(now: () => now);
    final observedCooldowns = <Duration>[];

    breaker.recordCycle(success: true, conflictCount: 10);
    observedCooldowns.add(breaker.activeCooldown!);
    for (var reopen = 0; reopen < 5; reopen++) {
      now = breaker.cooldownUntil!;
      expect(breaker.canStartAutomaticSync(), isTrue);
      expect(breaker.state, SyncConflictBreakerState.halfOpen);
      breaker.recordCycle(success: true, conflictCount: 1);
      observedCooldowns.add(breaker.activeCooldown!);
    }

    expect(observedCooldowns, const [
      Duration(minutes: 5),
      Duration(minutes: 10),
      Duration(minutes: 20),
      Duration(minutes: 40),
      Duration(minutes: 60),
      Duration(minutes: 60),
    ]);

    now = breaker.cooldownUntil!;
    expect(breaker.canStartAutomaticSync(), isTrue);
    breaker.recordCycle(success: true, conflictCount: 0);

    expect(breaker.state, SyncConflictBreakerState.closed);
    expect(breaker.nextCooldown, const Duration(minutes: 5));

    breaker.recordCycle(success: true, conflictCount: 10);
    expect(breaker.activeCooldown, const Duration(minutes: 5));
  });

  test(
    'manual sync bypasses an open breaker and a clean result closes it',
    () async {
      final breaker = SyncConflictCircuitBreaker();
      breaker.recordCycle(success: true, conflictCount: 10);
      final syncService = MockSyncService();
      final auth = MockSyncAuthService();
      final connectivity = _MockSupabaseConnectivityService();
      when(
        () => connectivity.isSupabaseReachable(),
      ).thenAnswer((_) async => true);
      when(() => syncService.sync()).thenAnswer((_) async {
        final result = SyncResult.success();
        breaker.recordCycle(
          success: result.success,
          conflictCount: result.conflictCount,
          runId: SyncLog.newRunId(),
        );
        return result;
      });
      final container = _schedulerContainer(
        breaker: breaker,
        syncService: syncService,
        auth: auth,
        connectivity: connectivity,
      );
      addTearDown(container.dispose);
      final scheduler = container.read(syncSchedulerProvider);

      final result = await scheduler.syncNow();

      expect(result.success, isTrue);
      verify(() => syncService.sync()).called(1);
      expect(breaker.state, SyncConflictBreakerState.closed);
      expect(breaker.nextCooldown, const Duration(minutes: 5));
    },
  );

  test('an open episode emits no more degraded events while refused', () {
    final events = <LogEvent>[];
    final breaker = SyncConflictCircuitBreaker(eventObserver: events.add);
    breaker.recordCycle(success: true, conflictCount: 10);

    for (var attempt = 0; attempt < 20; attempt++) {
      expect(breaker.canStartAutomaticSync(), isFalse);
    }

    expect(
      events.where((event) => event == LogEvents.syncConflictBreakerDegraded),
      hasLength(1),
    );
  });

  test(
    'retry jitter is bounded, deterministic, and zero reproduces legacy',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final samples = <double>[-1, -0.5, 0, 0.5, 1];
      var sampleIndex = 0;
      final jittered = SyncQueueManager(
        db,
        retryJitter: () => samples[sampleIndex++],
      );
      final zeroJitter = SyncQueueManager(db, retryJitter: () => 0);
      final lowerBound = SyncQueueManager(db, retryJitter: () => -1);
      final upperBound = SyncQueueManager(db, retryJitter: () => 1);
      const legacy = <Duration>[
        Duration(seconds: 5),
        Duration(seconds: 10),
        Duration(seconds: 20),
        Duration(seconds: 40),
        Duration(seconds: 80),
      ];

      expect(
        List<Duration>.generate(
          SyncQueueManager.maxRetries,
          jittered.retryDelayForAttempt,
        ),
        const [
          Duration(seconds: 4),
          Duration(seconds: 9),
          Duration(seconds: 20),
          Duration(seconds: 44),
          Duration(seconds: 96),
        ],
      );
      expect(
        List<Duration>.generate(
          SyncQueueManager.maxRetries,
          zeroJitter.retryDelayForAttempt,
        ),
        legacy,
      );
      for (var retry = 0; retry < SyncQueueManager.maxRetries; retry++) {
        expect(
          lowerBound.retryDelayForAttempt(retry).inMilliseconds,
          (legacy[retry].inMilliseconds * 0.8).round(),
        );
        expect(
          upperBound.retryDelayForAttempt(retry).inMilliseconds,
          (legacy[retry].inMilliseconds * 1.2).round(),
        );
      }
    },
  );
}
