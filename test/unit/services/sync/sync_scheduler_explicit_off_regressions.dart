// SPDX-License-Identifier: MIT
part of 'sync_scheduler_recovery_test.dart';

void _registerSchedulerConsentRegressions() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final value in <String?>[null, 'false', 'unreadable']) {
    test(
      'Sync now button admission preserves missing consent=$value',
      () async {
        final storage = MockSecureStorageService();
        when(() => storage.read('sync_enabled')).thenAnswer((_) async {
          if (value == 'unreadable') throw StateError('private-canary');
          return value;
        });
        final engine = MockSyncService();
        final container = ProviderContainer(
          overrides: [
            secureStorageProvider.overrideWithValue(storage),
            syncServiceProvider.overrideWithValue(engine),
            syncEnabledProvider.overrideWith((ref) async => false),
          ],
        );
        addTearDown(container.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await container.read(syncEnabledProvider.future);
        expect(
          await container.read(deviceSyncAdmissionProvider.future),
          value == null,
        );
        expect(
          logs.where((line) => line.contains('event=sync.cycle.failed')),
          hasLength(value == 'unreadable' ? 1 : 0),
        );
      },
    );
  }
  test('quick push off refuses before any server probe', () async {
    final storage = MockSecureStorageService();
    when(() => storage.read('sync_enabled')).thenAnswer((_) async => 'false');
    final connectivity = _Connectivity();
    when(
      () => connectivity.isSupabaseReachable(),
    ).thenThrow(StateError('off device must not probe'));
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(storage),
        isSyncReadyProvider.overrideWithValue(true),
        syncAccessProvider.overrideWithValue(true),
        isOnlineProvider.overrideWithValue(true),
        supabaseConnectivityProvider.overrideWithValue(connectivity),
      ],
    );
    addTearDown(container.dispose);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    expect(
      await container.read(syncSchedulerProvider).quickPushSync(),
      isFalse,
    );
    verifyNever(() => connectivity.isSupabaseReachable());
    expect(
      logs.where((line) => line.contains('reason=device_sync_disabled')),
      hasLength(1),
    );
    expect(logs.where((line) => line.contains('degraded')), isEmpty);
  });
  for (final value in <String?>[null, 'false', 'true']) {
    test('readable consent retains exact value=$value', () async {
      expect(
        await readDeviceSyncConsent(
          () async => value,
          'reset_activation',
          diagnosticScope: Object(),
        ),
        (readable: true, value: value),
      );
    });
  }
  test('reset read retries different failures with one diagnostic', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var reads = 0;
    expect(
      await readDeviceSyncConsent(
        () async {
          if (reads++ == 0) throw StateError('private-canary');
          throw ArgumentError('private-canary');
        },
        'reset_activation',
        diagnosticScope: Object(),
        retryOnce: true,
      ),
      (readable: false, value: null),
    );
    expect(reads, 2);
    expect(logs, hasLength(1));
    expect(logs.single, contains('event=sync.cycle.failed'));
    expect(logs.single, contains('errorCode=operation_invalid_state'));
    expect(logs.single, isNot(contains('private-canary')));
  });
  test(
    'unreadable consent diagnoses each stable cause once across callers',
    () async {
      final scope = Object();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      Future<String?> read() async => throw StateError('private-canary');
      expect(
        await isDeviceSyncExplicitlyDisabled(
          read,
          'manual',
          diagnosticScope: scope,
        ),
        isTrue,
      );
      expect(
        await isDeviceSyncExplicitlyDisabled(
          read,
          'push_only',
          diagnosticScope: scope,
        ),
        isTrue,
      );
      expect(
        await readDeviceSyncConsent(
          read,
          'reset_activation',
          diagnosticScope: scope,
        ),
        (readable: false, value: null),
      );
      expect(logs, hasLength(1));
      expect(logs.single, contains('errorCode=operation_invalid_state'));
      expect(
        await isDeviceSyncExplicitlyDisabled(
          () async => throw ArgumentError('private-canary'),
          'manual',
          diagnosticScope: scope,
        ),
        isTrue,
      );
      expect(logs, hasLength(2));
      expect(logs.join(), isNot(contains('private-canary')));
      expect(
        await isDeviceSyncExplicitlyDisabled(
          () async => 'false',
          'manual',
          diagnosticScope: scope,
        ),
        isTrue,
      );
    },
  );
  test('consent provider failure reports a stable diagnostic', () async {
    final engine = MockSyncService();
    when(() => engine.unsubscribeFromRealtime()).thenAnswer((_) async {});
    final container = ProviderContainer(
      overrides: [
        syncServiceProvider.overrideWithValue(engine),
        isSyncReadyProvider.overrideWithValue(false),
        syncAccessProvider.overrideWithValue(false),
        syncEnabledProvider.overrideWith(
          (ref) async => throw StateError('unavailable'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    container.read(syncSchedulerProvider).startPeriodicSyncForTesting();
    await expectLater(
      container.read(syncEnabledProvider.future),
      throwsStateError,
    );
    await container.pump();
    expect(
      logs,
      contains(
        allOf(
          contains('event=sync.cycle.failed'),
          contains('trigger=consent_changed'),
          contains('errorCode=operation_invalid_state'),
        ),
      ),
    );
  });
  test('sync switched on again does not wait for the retry delay', () async {
    var stored = 'true';
    final storage = MockSecureStorageService();
    when(() => storage.read('sync_enabled')).thenAnswer((_) async => stored);
    final engine = MockSyncService();
    when(() => engine.unsubscribeFromRealtime()).thenAnswer((_) async {});
    when(
      () => engine.subscribeToRealtimeUpdates(),
    ).thenAnswer((_) async => true);
    var cycles = 0;
    when(() => engine.sync()).thenAnswer((_) async {
      cycles++;
      return SyncResult(success: false);
    });
    final auth = MockSyncAuthService();
    when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
    final connectivity = _Connectivity();
    when(
      () => connectivity.isSupabaseReachable(),
    ).thenAnswer((_) async => true);
    final now = DateTime.utc(2030);
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(storage),
        syncServiceProvider.overrideWithValue(engine),
        syncAuthProvider.overrideWithValue(auth),
        supabaseConnectivityProvider.overrideWithValue(connectivity),
        isSyncReadyProvider.overrideWithValue(true),
        syncAccessProvider.overrideWithValue(true),
        syncEnabledProvider.overrideWith((ref) async => stored == 'true'),
        syncSchedulerProvider.overrideWith((ref) {
          final scheduler = SyncScheduler(ref, now: () => now);
          ref.onDispose(scheduler.dispose);
          return scheduler;
        }),
      ],
    );
    addTearDown(container.dispose);
    final scheduler = container.read(syncSchedulerProvider)
      ..startPeriodicSyncForTesting();
    Future<void> store(String value) async {
      stored = value;
      container.invalidate(syncEnabledProvider);
      await container.read(syncEnabledProvider.future);
      await container.pump();
    }

    await container.read(syncEnabledProvider.future);
    await scheduler.triggerSyncForTesting();
    expect(cycles, 1);
    await store('true');
    await scheduler.triggerSyncForTesting();
    expect(cycles, 1, reason: 'only a change from off to on ends the delay');

    await store('false');
    await store('true');
    await scheduler.triggerSyncForTesting();

    expect(cycles, 2);
  });
  for (final value in ['false', null]) {
    test(
      'consent change sync_enabled=$value tears down only explicit off',
      () async {
        String? stored = 'true';
        final storage = MockSecureStorageService();
        when(
          () => storage.read('sync_enabled'),
        ).thenAnswer((_) async => stored);
        final engine = MockSyncService();
        when(() => engine.unsubscribeFromRealtime()).thenAnswer((_) async {});
        final container = ProviderContainer(
          overrides: [
            secureStorageProvider.overrideWithValue(storage),
            syncServiceProvider.overrideWithValue(engine),
            isSyncReadyProvider.overrideWithValue(false),
            syncAccessProvider.overrideWithValue(false),
            syncEnabledProvider.overrideWith((ref) async => stored == 'true'),
          ],
        );
        addTearDown(container.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        container.read(syncSchedulerProvider).startPeriodicSyncForTesting();
        await container.read(syncEnabledProvider.future);
        stored = value;
        container.invalidate(syncEnabledProvider);
        await container.read(syncEnabledProvider.future);
        await container.pump();
        if (value == 'false') {
          verify(() => engine.unsubscribeFromRealtime()).called(1);
          expect(
            logs,
            contains(
              allOf(
                contains('reason=device_sync_disabled'),
                contains('trigger=consent_changed'),
              ),
            ),
          );
        } else {
          verifyNever(() => engine.unsubscribeFromRealtime());
        }
      },
    );
  }
  for (final value in ['false', null, 'unreadable']) {
    for (final trigger in [
      'pending_from_background',
      'network_reconnect',
      'resume_offline',
      'manual',
      'periodic',
      'quick_push',
    ]) {
      test('$trigger sync_enabled=$value respects explicit off only', () async {
        final storage = MockSecureStorageService();
        when(() => storage.read('sync_enabled')).thenAnswer((_) async {
          if (value == 'unreadable') throw StateError('private-canary');
          return value;
        });
        final queue = MockSyncQueueManager();
        when(() => queue.getPendingCount()).thenAnswer((_) async => 1);
        final lifecycle = _Lifecycle();
        when(() => lifecycle.isInBackground).thenReturn(false);
        final auth = MockSyncAuthService();
        when(
          () => auth.readSyncEnabledRaw(),
        ).thenAnswer((_) => storage.read('sync_enabled'));
        when(
          () => auth.isSyncEnabled(),
        ).thenAnswer((_) async => value == 'true');

        when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
        final engine = MockSyncService();
        when(
          () => engine.pushOnly(),
        ).thenAnswer((_) async => SyncResult(success: true));
        when(() => engine.sync()).thenAnswer(
          (_) async =>
              SyncResult.failure(SyncBlockReason.entitlementUnverified),
        );
        when(
          () => engine.subscribeToRealtimeUpdates(),
        ).thenAnswer((_) async => true);
        final connectivity = _Connectivity();
        when(
          () => connectivity.isSupabaseReachable(),
        ).thenAnswer((_) async => true);
        final container = ProviderContainer(
          overrides: [
            secureStorageProvider.overrideWithValue(storage),
            syncQueueManagerProvider.overrideWithValue(queue),
            appLifecycleServiceProvider.overrideWithValue(lifecycle),
            isOnlineProvider.overrideWithValue(true),
            syncAuthProvider.overrideWithValue(auth),
            syncServiceProvider.overrideWithValue(engine),
            isSyncReadyProvider.overrideWithValue(true),
            syncAccessProvider.overrideWithValue(true),
            supabaseConnectivityProvider.overrideWithValue(connectivity),
          ],
        );
        addTearDown(container.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final scheduler = container.read(syncSchedulerProvider);
        if (trigger == 'periodic') {
          await scheduler.checkAndSyncForTesting();
        } else if (trigger == 'quick_push') {
          await scheduler.quickPushSync();
        } else if (trigger == 'manual') {
          await scheduler.syncNow();
        } else {
          await scheduler.triggerSyncForTesting(reason: trigger);
        }
        if (value == 'false' ||
            value == 'unreadable' ||
            trigger == 'periodic') {
          verifyNever(() => engine.sync());
          verifyNever(() => engine.pushOnly());
          if (value == 'false') {
            expect(
              logs,
              contains(
                allOf(
                  contains('reason=device_sync_disabled'),
                  contains('trigger=$trigger'),
                ),
              ),
            );
          }
        } else {
          if (trigger == 'quick_push') {
            verify(() => engine.pushOnly()).called(1);
          } else {
            verify(() => engine.sync()).called(1);
          }
        }
        if (value == 'unreadable') {
          verify(
            () => engine.reportDeviceConsentReadFailure(),
          ).called(greaterThanOrEqualTo(1));
          final failures = logs.where(
            (line) => line.contains('event=sync.cycle.failed'),
          );
          expect(failures, hasLength(1));
          expect(
            failures.single,
            contains('errorCode=operation_invalid_state'),
          );
          expect(logs.join(), isNot(contains('private-canary')));
        }
      });
    }
  }
}
