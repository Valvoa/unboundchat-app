// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:battery_plus/battery_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:battery_plus_platform_interface/battery_plus_platform_interface.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// ignore: depend_on_referenced_packages
import 'package:nm/nm.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/chat/generated_image_attachment_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/supabase_connectivity_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_scheduler.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
// ignore: depend_on_referenced_packages
import 'package:upower/upower.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_switch_on.dart';

part 'sync_scheduler_explicit_off_regressions.dart';

class _Connectivity extends Mock implements SupabaseConnectivityService {}

class _Battery extends Mock implements BatteryService {}

class _Lifecycle extends Mock implements AppLifecycleService {}

class _Images extends Mock implements GeneratedImageAttachmentService {}

/// Like nm's connect() with no system D-Bus: one unawaited failure leaks into
/// the calling zone, and the connection never completes.
class _LeakingNetworkManagerClient extends Fake
    implements NetworkManagerClient {
  int connectCalls = 0;

  @override
  Future<void> connect() {
    connectCalls++;
    unawaited(Future<void>.error(StateError('private-dbus-leak')));
    return Completer<void>().future;
  }

  @override
  Future<void> close() async {}
}

/// UPower that takes the connection and never answers a query.
class _SilentUPowerClient extends Fake implements UPowerClient {
  _SilentUPowerClient() {
    clientsOpen++;
  }

  static int clientsOpen = 0;

  @override
  Future<void> connect() => Completer<void>().future;

  @override
  Future<void> close() async => clientsOpen--;
}

final _ready = StateProvider<bool>((ref) => true);
final _access = StateProvider<bool>((ref) => true);

class _Harness {
  final service = MockSyncService();
  final auth = MockSyncAuthService();
  final connectivity = _Connectivity();
  final battery = _Battery();
  final lifecycle = _Lifecycle();
  final images = _Images();
  late final ProviderContainer container;
  late final SyncScheduler scheduler;
  int checks = 0;

  _Harness({
    bool online = false,
    bool mockQueue = false,
    SecureStorageService? consentStorage,
  }) {
    final queue = MockSyncQueueManager();
    when(() => queue.getPendingCount()).thenAnswer((_) async => 0);
    when(() => service.sync()).thenAnswer(
      (_) async =>
          SyncResult.failureForReason(SyncStatusReason.subscriptionRequired),
    );
    when(
      () => service.subscribeToRealtimeUpdates(),
    ).thenAnswer((_) async => true);
    when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
    when(() => auth.getAttachmentSyncEnabled()).thenAnswer((_) async => false);
    when(
      () => connectivity.isSupabaseReachable(),
    ).thenAnswer((_) async => true);
    when(() => battery.initialize()).thenAnswer((_) async {});
    when(
      () => images.migrateEmbeddedGeneratedImages(),
    ).thenAnswer((_) async => 0);
    // Each periodic/initial check reads this getter once. Stay in background
    // so cadence tests do not depend on queue, battery, or wall-clock backoff.
    when(() => lifecycle.isInBackground).thenAnswer((_) {
      checks++;
      return true;
    });
    container = ProviderContainer(
      overrides: [
        if (consentStorage != null)
          secureStorageProvider.overrideWithValue(consentStorage),
        if (mockQueue) syncQueueManagerProvider.overrideWithValue(queue),
        syncAccessProvider.overrideWith((ref) => ref.watch(_access)),
        isSyncReadyProvider.overrideWith((ref) => ref.watch(_ready)),
        isOnlineProvider.overrideWithValue(online),
        networkStatusProvider.overrideWithValue(NetworkStatus.offline),
        syncServiceProvider.overrideWithValue(service),
        syncAuthProvider.overrideWithValue(auth),
        supabaseConnectivityProvider.overrideWithValue(connectivity),
        batteryServiceProvider.overrideWithValue(battery),
        appLifecycleServiceProvider.overrideWithValue(lifecycle),
        generatedImageAttachmentServiceProvider.overrideWithValue(images),
        titleGenSyncCallbackProvider.overrideWith((ref) {}),
        modelSettingsSyncCallbackProvider.overrideWith((ref) {}),
        webSearchSettingsSyncCallbackProvider.overrideWith((ref) {}),
        systemPromptsSyncCallbackProvider.overrideWith((ref) {}),
        chatRetentionSyncCallbackProvider.overrideWith((ref) {}),
      ],
    );
    scheduler = container.read(syncSchedulerProvider);
  }

  void access(bool allowed) {
    container.read(_access.notifier).state = allowed;
    container.read(syncAccessProvider);
  }
}

void main() {
  group('device consent', _registerSchedulerConsentRegressions);
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  testWidgets('a battery that never answers does not hold up the scheduler', (
    tester,
  ) async {
    final previousPlatform = BatteryPlatform.instance;
    BatteryPlatform.instance = BatteryPlusLinuxPlugin()
      ..createClient = _SilentUPowerClient.new;
    addTearDown(() => BatteryPlatform.instance = previousPlatform);
    final h = _Harness();
    addTearDown(h.container.dispose);
    final service = BatteryService();
    addTearDown(service.dispose);
    when(() => h.battery.initialize()).thenAnswer((_) => service.initialize());
    unawaited(h.scheduler.initialize());
    await tester.pump();
    expect(h.scheduler.hasActivePeriodicTimer, isFalse);
    await tester.pump(InteractionBudgets.storage);
    expect(h.scheduler.hasActivePeriodicTimer, isTrue);
    expect(service.lastKnownInfo.isAvailable, isFalse);
    // The unanswered query closed its client; the change listener keeps one.
    expect(_SilentUPowerClient.clientsOpen, 1);
    h.container.dispose();
    service.dispose();
  });

  test('disabled device sync does not inspect pending uploads', () async {
    final h = _Harness(online: true);
    addTearDown(h.container.dispose);
    when(() => h.lifecycle.isInBackground).thenReturn(false);
    when(() => h.auth.isSyncEnabled()).thenAnswer((_) async => false);
    await h.scheduler.checkAndSyncForTesting();
    verify(() => h.auth.isSyncEnabled()).called(1);
    verifyNever(() => h.service.sync());
    verifyNever(() => h.service.subscribeToRealtimeUpdates());
  });

  for (final choice in [false, null]) {
    test(
      'unchosen setup blocks pause, reconnect, resume, timer and realtime, choice=$choice',
      () async {
        final fixture = StagedAnonymousAccount(syncChosen: choice);
        await fixture.controller.resumePendingAnonymousEncryptionSetup();
        expect(fixture.encryption.password, isNotNull);
        expect(await fixture.auth.readSyncEnabledRaw(), 'false');
        // Independent schedulers let both events pass their debounce checks.
        for (final trigger in ['network_reconnect', 'resume_offline']) {
          final h = _Harness(
            online: true,
            mockQueue: true,
            consentStorage: fixture.storage,
          );
          addTearDown(h.container.dispose);
          when(
            h.auth.isSyncEnabled,
          ).thenAnswer((_) => fixture.auth.isSyncEnabled());
          when(() => h.lifecycle.isInBackground).thenReturn(false);
          when(h.service.unsubscribeFromRealtime).thenAnswer((_) async {});
          await h.scheduler.initialize();
          verify(h.service.unsubscribeFromRealtime).called(1);
          expect(await h.scheduler.quickPushSync(), isFalse);
          await h.scheduler.triggerSyncForTesting(reason: trigger);
          await h.scheduler.checkAndSyncForTesting();
          verifyNever(h.connectivity.isSupabaseReachable);
          verifyNever(h.service.subscribeToRealtimeUpdates);
          verifyNever(h.service.sync);
        }
      },
    );
  }

  for (final value in <String?>[null, 'false', 'unreadable']) {
    test('startup realtime consent=$value preserves master absence', () async {
      final storage = MockSecureStorageService();
      when(() => storage.read('sync_enabled')).thenAnswer((_) async {
        if (value == 'unreadable') throw StateError('private-canary');
        return value;
      });
      final h = _Harness(
        online: true,
        mockQueue: true,
        consentStorage: storage,
      );
      addTearDown(h.container.dispose);
      when(() => h.auth.isSyncEnabled()).thenAnswer((_) async => false);
      when(() => h.service.unsubscribeFromRealtime()).thenAnswer((_) async {});
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await h.scheduler.initialize();
      if (value == null) {
        verify(() => h.service.subscribeToRealtimeUpdates()).called(1);
      } else {
        verifyNever(() => h.service.subscribeToRealtimeUpdates());
        expect(
          logs,
          contains(
            contains(
              value == 'unreadable'
                  ? 'event=sync.cycle.failed'
                  : 'reason=device_sync_disabled',
            ),
          ),
        );
      }
      if (value == 'unreadable') {
        verify(
          () => h.service.reportDeviceConsentReadFailure(),
        ).called(greaterThanOrEqualTo(1));
      }
      verifyNever(() => h.service.sync());
      expect(logs.join(), isNot(contains('private-canary')));
    });
  }

  test('periodic unreadable enable flag blocks transfers', () async {
    final h = _Harness(online: true, mockQueue: true);
    addTearDown(h.container.dispose);
    when(() => h.lifecycle.isInBackground).thenReturn(false);
    when(() => h.auth.isSyncEnabled()).thenThrow(StateError('private-canary'));
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await h.scheduler.checkAndSyncForTesting();
    verifyNever(() => h.service.sync());
    final failures = logs.where(
      (line) =>
          line.contains('event=sync.cycle.failed') &&
          line.contains('trigger=periodic'),
    );
    expect(failures, hasLength(1));
    expect(failures.single, contains('errorCode=operation_invalid_state'));
    expect(logs.join(), isNot(contains('private-canary')));
  });

  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('scheduled state failure identifies the scheduler boundary', () async {
    final h = _Harness();
    addTearDown(h.container.dispose);
    when(
      () => h.service.sync(),
    ).thenThrow(StateError('private-scheduler-canary'));
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await h.scheduler.triggerSyncForTesting();
    final failure = lines.singleWhere(
      (line) => line.contains('event=sync.cycle.failed '),
    );
    expect(failure, contains('errorCode=sync_scheduler_state_invalid'));
    expect(failure, contains('errorType=StateError'));
    expect(lines.join(), isNot(contains('private-scheduler-canary')));
  });

  testWidgets(
    'denial pauses timer and returning entitlement restarts one timer',
    (tester) async {
      final h = _Harness();
      addTearDown(h.container.dispose);
      h.scheduler.startPeriodicSyncForTesting();
      await h.scheduler.syncNow();
      await tester.pump(Duration.zero);
      expect(h.scheduler.hasActivePeriodicTimer, isFalse);
      h.access(false);
      h.access(true);
      await tester.pump(Duration.zero);
      expect(h.scheduler.hasActivePeriodicTimer, isTrue);
      await tester.pump(const Duration(seconds: 5));
      final initialChecks = h.checks;
      await tester.pump(const Duration(seconds: 90));
      expect(h.checks - initialChecks, 3);
      h.scheduler.dispose();
    },
  );

  testWidgets(
    'returning access leaves the active timer and its cadence alone',
    (tester) async {
      final h = _Harness();
      addTearDown(h.container.dispose);
      h.scheduler.startPeriodicSyncForTesting();
      await tester.pump(const Duration(seconds: 10));
      expect(h.checks, 1);
      h.access(false);
      h.access(true);
      await tester.pump(Duration.zero);
      await tester.pump(const Duration(seconds: 20));
      expect(h.checks, 2);
      await tester.pump(const Duration(seconds: 60));
      expect(h.checks, 4);
      h.scheduler.dispose();
    },
  );

  testWidgets(
    'returning access after disposal does not restart or read providers',
    (tester) async {
      final h = _Harness();
      h.scheduler.startPeriodicSyncForTesting();
      h.access(false);
      h.scheduler.dispose();
      h.access(true);
      await tester.pump(Duration.zero);
      expect(h.scheduler.hasActivePeriodicTimer, isFalse);
      h.container.dispose();
      await tester.pump(const Duration(seconds: 95));
      expect(h.checks, 0);
      verifyNever(() => h.service.sync());
    },
  );

  testWidgets('access waits for readiness before restarting', (tester) async {
    final h = _Harness();
    addTearDown(h.container.dispose);
    h.scheduler.startPeriodicSyncForTesting();
    await h.scheduler.syncNow();
    await tester.pump(Duration.zero);
    h.access(false);
    h.container.read(_ready.notifier).state = false;
    h.container.read(isSyncReadyProvider);
    h.access(true);
    expect(h.scheduler.hasActivePeriodicTimer, isFalse);
    h.container.read(_ready.notifier).state = true;
    h.container.read(isSyncReadyProvider);
    expect(h.scheduler.hasActivePeriodicTimer, isTrue);
    await tester.pump(Duration.zero);
    h.scheduler.dispose();
  });

  testWidgets('denial cancels the pending initial check too', (tester) async {
    final h = _Harness();
    addTearDown(h.container.dispose);
    h.scheduler.startPeriodicSyncForTesting();
    await h.scheduler.syncNow();
    await tester.pump(Duration.zero);
    await tester.pump(const Duration(seconds: 95));
    expect(h.scheduler.hasActivePeriodicTimer, isFalse);
    expect(h.checks, 0);
  });

  for (final automatic in [false, true]) {
    testWidgets(
      'successful ${automatic ? 'triggered' : 'manual'} sync restarts timer',
      (tester) async {
        final h = _Harness();
        addTearDown(h.container.dispose);
        h.scheduler.startPeriodicSyncForTesting();
        await h.scheduler.syncNow();
        await tester.pump(Duration.zero);
        expect(h.scheduler.hasActivePeriodicTimer, isFalse);
        when(
          () => h.service.sync(),
        ).thenAnswer((_) async => SyncResult.success());
        if (automatic) {
          await h.scheduler.triggerSyncForTesting();
        } else {
          await h.scheduler.syncNow();
        }
        await tester.pump(Duration.zero);
        expect(h.scheduler.hasActivePeriodicTimer, isTrue);
        h.scheduler.dispose();
      },
    );
  }

  testWidgets(
    'successful manual sync cannot start an uninitialized scheduler',
    (tester) async {
      final h = _Harness();
      addTearDown(h.container.dispose);
      when(
        () => h.service.sync(),
      ).thenAnswer((_) async => SyncResult.success());
      await h.scheduler.syncNow();
      await tester.pump(Duration.zero);
      expect(h.scheduler.hasActivePeriodicTimer, isFalse);
    },
  );

  testWidgets(
    'account switch cancels old delayed work and keeps one scheduler',
    (tester) async {
      final h = _Harness();
      addTearDown(h.container.dispose);
      h.scheduler.startPeriodicSyncForTesting();
      await tester.pump(const Duration(seconds: 4));
      h.container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('account-b'));
      await tester.pump(Duration.zero);
      expect(h.container.read(syncSchedulerProvider), same(h.scheduler));
      await tester.pump(const Duration(seconds: 1));
      expect(h.checks, 0);
      await tester.pump(const Duration(seconds: 4));
      expect(h.checks, 1);
      await tester.pump(const Duration(seconds: 90));
      expect(h.checks, 4);
      h.scheduler.dispose();
    },
  );

  testWidgets('production initial check does not read after disposal', (
    tester,
  ) async {
    final h = _Harness();
    await h.scheduler.initialize();
    await tester.pump(Duration.zero);
    expect(h.scheduler.hasActivePeriodicTimer, isTrue);
    h.container.dispose();
    await tester.pump(const Duration(seconds: 5));
    expect(h.checks, 0);
    verifyNever(() => h.service.sync());
  });

  testWidgets(
    'a Linux connectivity listener failure stays in its zone and is logged once',
    (tester) async {
      final previousPlatform = ConnectivityPlatform.instance;
      addTearDown(() => ConnectivityPlatform.instance = previousPlatform);
      final client = _LeakingNetworkManagerClient();
      ConnectivityPlatform.instance = ConnectivityPlusLinuxPlugin()
        ..createClient = () => client;
      final h = _Harness();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final uncaught = <Object>[];
      await runZonedGuarded(
        h.scheduler.initialize,
        (error, _) => uncaught.add(error),
      );
      await tester.pump();

      expect(client.connectCalls, 1);
      expect(
        (
          uncaught: uncaught.length,
          diagnostics: lines
              .where(
                (line) => line.contains('event=api.connectivity_stream.failed'),
              )
              .length,
        ),
        (uncaught: 0, diagnostics: 1),
        reason: 'Captured error types: ${uncaught.map((e) => e.runtimeType)}',
      );
      expect(lines.join('\n'), isNot(contains('private-dbus-leak')));
      h.container.dispose();
      await tester.pump(const Duration(seconds: 5));
    },
  );

  test('account B has a fresh breaker after account A trips it', () {
    final h = _Harness();
    addTearDown(h.container.dispose);
    final identity = h.container.read(localDataIdentityProvider.notifier);
    identity.setForTesting(LocalDataIdentity.authenticated('account-a'));
    final a = h.container.read(syncConflictCircuitBreakerProvider);
    a.recordCycle(success: true, conflictCount: 10);
    expect(a.canStartAutomaticSync(), isFalse);
    identity.setForTesting(LocalDataIdentity.authenticated('account-b'));
    final b = h.container.read(syncConflictCircuitBreakerProvider);
    expect(b.canStartAutomaticSync(), isTrue);
    expect(identical(a, b), isFalse);
    expect(a.canStartAutomaticSync(), isFalse);
  });
}
