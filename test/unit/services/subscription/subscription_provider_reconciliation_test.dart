// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/subscription/subscription_sync_service.dart';

import '../../../helpers/deployment_fixtures.dart';

class _FakeSubscriptionSyncService extends SubscriptionSyncService {
  _FakeSubscriptionSyncService(
    super.supabase,
    super.db, {
    required this.cached,
    required this.synced,
  });

  SubscriptionStatus cached;
  SubscriptionStatus synced;
  final controller = StreamController<SubscriptionStatus>.broadcast();
  final writtenStatuses = <SubscriptionStatus>[];
  Completer<void>? cachedStatusStarted;
  Completer<void>? cachedStatusRelease;
  Object? writeFailure;
  bool _disposed = false;

  @override
  Stream<SubscriptionStatus> get statusStream => controller.stream;

  @override
  Future<SubscriptionStatus> getCachedStatus() async {
    final release = cachedStatusRelease;
    if (release != null) {
      final started = cachedStatusStarted;
      if (started != null && !started.isCompleted) started.complete();
      await release.future;
    }
    return cached;
  }

  @override
  Future<SubscriptionStatus> syncStatus() async => synced;

  @override
  Future<void> writeStatus(SubscriptionStatus status) async {
    writtenStatuses.add(status);
    if (writeFailure case final error?) throw error;
  }

  void emit(SubscriptionStatus status) => controller.add(status);

  void emitError(Object error) => controller.addError(error);

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    controller.close();
    super.dispose();
  }
}

class _FakeRevenueCatService extends RevenueCatService {
  _FakeRevenueCatService(super.supabase);

  final controller = StreamController<SubscriptionStatus>.broadcast();
  SubscriptionStatus knownStatus = SubscriptionStatus.free(
    verification: EntitlementVerification.unknown,
  );

  @override
  Stream<SubscriptionStatus> get statusStream => controller.stream;

  @override
  SubscriptionStatus get currentStatus => knownStatus;

  void emit(SubscriptionStatus status) {
    knownStatus = status;
    controller.add(status);
  }

  void emitError(Object error) => controller.addError(error);

  @override
  void dispose() {
    controller.close();
    super.dispose();
  }
}

class _FakeDesktopSubscriptionService extends DesktopSubscriptionService {
  _FakeDesktopSubscriptionService({
    required this.configured,
    required List<SubscriptionStatus> checks,
  }) : _checks = checks;

  final bool configured;
  final List<SubscriptionStatus> _checks;
  int checkCount = 0;
  bool _disposed = false;

  @override
  bool get isConfigured => configured;

  @override
  Future<SubscriptionStatus> checkEntitlement(String userId) async {
    checkCount++;
    if (_checks.isEmpty) {
      return SubscriptionStatus.free(
        userId: userId,
        verification: EntitlementVerification.unknown,
      );
    }
    return _checks.removeAt(0);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    super.dispose();
  }
}

User _user(String id) {
  return User(
    id: id,
    appMetadata: const {},
    userMetadata: const {},
    aud: 'authenticated',
    createdAt: DateTime.utc(2026, 7, 19).toIso8601String(),
  );
}

Future<void> _waitUntil(
  bool Function() condition, {
  String state = 'provider state',
}) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('Timed out waiting for $state');
}

void main() {
  // Use the gate's production profile with Hermes off. Without it, RevenueCat
  // is disabled and the provider never reconciles.
  setUp(() {
    if (!BackendBuildProfile.selected.isConfigured) {
      final previous = BackendBuildProfile.debugSelectedOverride;
      BackendBuildProfile.debugSelectedOverride =
          BackendBuildProfile.fromValues({
            ...DeploymentFixtures.values('production'),
            BackendBuildProfileDefines.hermesEnvironment: 'off',
          });
      addTearDown(() => BackendBuildProfile.debugSelectedOverride = previous);
    }
  });

  for (final entry in [
    (
      StateError('PRIVATE_SUBSCRIPTION_CANARY'),
      'failed',
      'operation_invalid_state',
      'invalid_state',
    ),
    (
      TimeoutException('PRIVATE_SUBSCRIPTION_CANARY'),
      'timed_out',
      'operation_timed_out',
      'deadline_exceeded',
    ),
    (
      const AsyncOperationCancelledException('lifetime_retired'),
      'cancelled',
      'async_operation_cancelled',
      'lifetime_retired',
    ),
    (
      Exception('PRIVATE_SUBSCRIPTION_CANARY'),
      'failed',
      'subscription_server_refresh_failed',
      'unclassified_exception',
    ),
  ]) {
    test('store reconciliation write fallback diagnoses ${entry.$2} '
        '${entry.$4} without dropping the status stream', () async {
      PlatformUI.debugIsDesktopOverride = false;
      AppConfig.debugApplePureByokOverride = false;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(() {
        AppLogger.instance.clearSessionSink();
        PlatformUI.debugIsDesktopOverride = null;
        AppConfig.debugApplePureByokOverride = null;
      });
      final now = DateTime.utc(2026, 10, 30);
      final supabase = SupabaseClient(
        'https://example.supabase.co',
        'anon-key',
      );
      addTearDown(supabase.dispose);
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final server = SubscriptionStatus(
        userId: 'user-1',
        isPro: true,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
        trialExpiresAt: now.add(const Duration(days: 3)),
        verification: EntitlementVerification.server,
      );
      final sync = _FakeSubscriptionSyncService(
        supabase,
        db,
        cached: server.copyWith(verification: EntitlementVerification.cached),
        synced: server,
      )..writeFailure = entry.$1;
      final store = _FakeRevenueCatService(supabase);
      addTearDown(sync.dispose);
      addTearDown(store.dispose);
      final container = ProviderContainer(
        overrides: [
          entitlementNowProvider.overrideWithValue(() => now),
          currentUserProvider.overrideWithValue(_user('user-1')),
          subscriptionSyncServiceProvider.overrideWithValue(sync),
          revenueCatServiceProvider.overrideWithValue(store),
        ],
      );
      addTearDown(container.dispose);
      final statuses = <SubscriptionStatus>[];
      final errors = <Object>[];
      final listener = container.listen(
        subscriptionStatusProvider,
        (_, current) => current.when(
          data: statuses.add,
          error: (error, stack) => errors.add(error),
          loading: () {},
        ),
        fireImmediately: true,
      );
      addTearDown(listener.close);
      await _waitUntil(
        () => statuses.any(
          (status) => status.verification == EntitlementVerification.server,
        ),
      );
      store.emit(
        SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.store,
        ),
      );
      await _waitUntil(
        () => logs.any(
          (line) => line.contains('event=subscription.server_refresh.'),
        ),
      );
      final terminal = logs
          .where((line) => line.contains('event=subscription.server_refresh.'))
          .single;
      expect(
        terminal,
        contains('event=subscription.server_refresh.${entry.$2}'),
      );
      expect(terminal, contains('reason=${entry.$4}'));
      expect(terminal, contains('errorCode=${entry.$3}'));
      expect(terminal, contains('errorRuntimeType='));
      expect(terminal, contains('phase=store_reconciliation_write'));
      expect(logs.join(), isNot(contains('PRIVATE_SUBSCRIPTION_CANARY')));
      expect(errors, isEmpty);
      final count = statuses.length;
      sync.emit(
        server.copyWith(trialExpiresAt: now.add(const Duration(days: 4))),
      );
      await _waitUntil(() => statuses.length > count);
      expect(errors, isEmpty);
    });
  }

  test('authoritative server DELETE removes a cached grant', () async {
    PlatformUI.debugIsDesktopOverride = false;
    AppConfig.debugApplePureByokOverride = false;
    addTearDown(() {
      PlatformUI.debugIsDesktopOverride = null;
      AppConfig.debugApplePureByokOverride = null;
    });

    final now = DateTime.utc(2026, 7, 22, 9);
    final supabase = SupabaseClient('https://example.supabase.co', 'anon-key');
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final cachedTrial = SubscriptionStatus(
      userId: 'user-1',
      isPro: true,
      planId: 'trial',
      status: SubscriptionPlanStatus.active,
      trialExpiresAt: now.add(const Duration(days: 3)),
      verification: EntitlementVerification.cached,
    );
    final serverTrial = cachedTrial.copyWith(
      verification: EntitlementVerification.server,
    );
    final syncService = _FakeSubscriptionSyncService(
      supabase,
      db,
      cached: cachedTrial,
      synced: serverTrial,
    );
    final revenueCat = _FakeRevenueCatService(supabase);
    addTearDown(syncService.dispose);
    addTearDown(revenueCat.dispose);

    final container = ProviderContainer(
      overrides: [
        entitlementNowProvider.overrideWithValue(() => now),
        currentUserProvider.overrideWithValue(_user('user-1')),
        subscriptionSyncServiceProvider.overrideWithValue(syncService),
        revenueCatServiceProvider.overrideWithValue(revenueCat),
        debugProHonoredProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final statuses = <SubscriptionStatus>[];
    final subscription = container.listen(
      subscriptionStatusProvider,
      (previous, current) => current.whenData(statuses.add),
      fireImmediately: true,
    );
    addTearDown(subscription.close);
    await _waitUntil(
      () => statuses.isNotEmpty && statuses.last.effectivelyProAt(now),
      state: 'cached trial',
    );

    syncService.emit(
      SubscriptionStatus.free(
        userId: 'user-1',
        verification: EntitlementVerification.serverBilling,
      ),
    );

    await _waitUntil(
      () =>
          statuses.last.verification == EntitlementVerification.serverBilling &&
          !statuses.last.effectivelyProAt(now),
      state: 'authoritative deletion',
    );
    expect(statuses.last.canConfirmEntitlementDenialAt(now), isTrue);
  });

  test(
    'reported repro: RevenueCat free cannot downgrade active server trial',
    () async {
      PlatformUI.debugIsDesktopOverride = false;
      AppConfig.debugApplePureByokOverride = false;
      addTearDown(() {
        PlatformUI.debugIsDesktopOverride = null;
        AppConfig.debugApplePureByokOverride = null;
      });

      final now = DateTime.utc(2026, 7, 19, 12);
      final supabase = SupabaseClient(
        'https://example.supabase.co',
        'anon-key',
      );
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final serverTrial = SubscriptionStatus(
        userId: 'user-1',
        isPro: false,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
        trialStartedAt: now.subtract(const Duration(days: 1)),
        trialExpiresAt: null,
        verification: EntitlementVerification.server,
      );
      final syncService = _FakeSubscriptionSyncService(
        supabase,
        db,
        cached: serverTrial.copyWith(
          verification: EntitlementVerification.cached,
        ),
        synced: serverTrial,
      );
      final revenueCat = _FakeRevenueCatService(supabase);
      addTearDown(syncService.dispose);
      addTearDown(revenueCat.dispose);

      final container = ProviderContainer(
        overrides: [
          entitlementNowProvider.overrideWithValue(() => now),
          currentUserProvider.overrideWithValue(_user('user-1')),
          subscriptionSyncServiceProvider.overrideWithValue(syncService),
          revenueCatServiceProvider.overrideWithValue(revenueCat),
          debugProHonoredProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      final statuses = <SubscriptionStatus>[];
      final subscription = container.listen(
        subscriptionStatusProvider,
        (previous, current) => current.whenData(statuses.add),
        fireImmediately: true,
      );
      addTearDown(subscription.close);

      await _waitUntil(
        () => statuses.any(
          (status) => status.verification == EntitlementVerification.server,
        ),
      );
      revenueCat.emit(
        SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.store,
        ),
      );
      await _waitUntil(
        () => statuses.any(
          (status) => status.verification == EntitlementVerification.reconciled,
        ),
      );

      final status = statuses.last;
      expect(status.planId, 'trial');
      expect(status.status, SubscriptionPlanStatus.active);
      expect(status.isPro, isTrue);
      expect(status.effectivelyProAt(now), isTrue);
      expect(container.read(effectiveProProvider), isTrue);
      expect(container.read(syncAccessProvider), isTrue);
      expect(syncService.writtenStatuses.single.planId, 'trial');
    },
  );

  test('mobile stream recovers after an upstream source error', () async {
    PlatformUI.debugIsDesktopOverride = false;
    AppConfig.debugApplePureByokOverride = false;
    addTearDown(() {
      PlatformUI.debugIsDesktopOverride = null;
      AppConfig.debugApplePureByokOverride = null;
    });

    final now = DateTime.utc(2026, 7, 19, 12);
    final supabase = SupabaseClient('https://example.supabase.co', 'anon-key');
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final syncService = _FakeSubscriptionSyncService(
      supabase,
      db,
      cached: SubscriptionStatus.free(
        userId: 'user-1',
        verification: EntitlementVerification.cached,
      ),
      synced: SubscriptionStatus(
        userId: 'user-1',
        isPro: true,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
        trialExpiresAt: now.add(const Duration(days: 3)),
        verification: EntitlementVerification.server,
      ),
    );
    final revenueCat = _FakeRevenueCatService(supabase);
    addTearDown(syncService.dispose);
    addTearDown(revenueCat.dispose);

    final container = ProviderContainer(
      overrides: [
        entitlementNowProvider.overrideWithValue(() => now),
        currentUserProvider.overrideWithValue(_user('user-1')),
        subscriptionSyncServiceProvider.overrideWithValue(syncService),
        revenueCatServiceProvider.overrideWithValue(revenueCat),
        debugProHonoredProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final statuses = <SubscriptionStatus>[];
    final providerErrors = <Object>[];
    final subscription = container.listen(
      subscriptionStatusProvider,
      (previous, current) => current.when(
        data: statuses.add,
        error: (error, stackTrace) => providerErrors.add(error),
        loading: () {},
      ),
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    await _waitUntil(
      () =>
          statuses.isNotEmpty &&
          statuses.last.planId == 'trial' &&
          statuses.last.verification == EntitlementVerification.server,
    );
    final beforeError = statuses.length;
    syncService.emitError(StateError('synthetic server failure'));
    await _waitUntil(
      () =>
          statuses.length > beforeError &&
          statuses.last.verification == EntitlementVerification.unknown,
    );
    syncService.emit(
      SubscriptionStatus(
        userId: 'user-1',
        isPro: true,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
        trialExpiresAt: now.add(const Duration(days: 3)),
        verification: EntitlementVerification.server,
      ),
    );
    await _waitUntil(() => statuses.last.effectivelyProAt(now));

    expect(providerErrors, isEmpty);
    expect(statuses.last.planId, 'trial');
    expect(statuses.last.verification, EntitlementVerification.server);
  });

  test('desktop active server trial survives verified store-free', () async {
    PlatformUI.debugIsDesktopOverride = true;
    AppConfig.debugApplePureByokOverride = false;
    addTearDown(() {
      PlatformUI.debugIsDesktopOverride = null;
      AppConfig.debugApplePureByokOverride = null;
    });

    final now = DateTime.utc(2026, 7, 19, 12);
    final supabase = SupabaseClient('https://example.supabase.co', 'anon-key');
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final trial = SubscriptionStatus(
      userId: 'user-1',
      isPro: true,
      planId: 'trial',
      status: SubscriptionPlanStatus.active,
      trialStartedAt: now.subtract(const Duration(days: 1)),
      trialExpiresAt: now.add(const Duration(days: 5)),
      verification: EntitlementVerification.server,
    );
    final syncService = _FakeSubscriptionSyncService(
      supabase,
      db,
      cached: trial.copyWith(verification: EntitlementVerification.cached),
      synced: trial,
    );
    final desktopService = _FakeDesktopSubscriptionService(
      configured: true,
      checks: [
        SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.store,
        ),
      ],
    );
    addTearDown(syncService.dispose);
    addTearDown(desktopService.dispose);

    final container = ProviderContainer(
      overrides: [
        entitlementNowProvider.overrideWithValue(() => now),
        currentUserProvider.overrideWithValue(_user('user-1')),
        subscriptionSyncServiceProvider.overrideWithValue(syncService),
        desktopSubscriptionServiceProvider.overrideWithValue(desktopService),
        debugProHonoredProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final statuses = <SubscriptionStatus>[];
    final subscription = container.listen(
      subscriptionStatusProvider,
      (previous, current) => current.whenData(statuses.add),
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    await _waitUntil(
      () => statuses.any(
        (status) =>
            status.planId == 'trial' &&
            status.verification == EntitlementVerification.reconciled,
      ),
    );

    expect(statuses.last.effectivelyProAt(now), isTrue);
  });

  test(
    'desktop subscription receives server emissions during startup',
    () async {
      PlatformUI.debugIsDesktopOverride = true;
      AppConfig.debugApplePureByokOverride = false;
      addTearDown(() {
        PlatformUI.debugIsDesktopOverride = null;
        AppConfig.debugApplePureByokOverride = null;
      });

      final now = DateTime.utc(2026, 7, 19, 12);
      final supabase = SupabaseClient(
        'https://example.supabase.co',
        'anon-key',
      );
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final syncService = _FakeSubscriptionSyncService(
        supabase,
        db,
        cached: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.cached,
        ),
        synced: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.server,
        ),
      );
      syncService.cachedStatusStarted = Completer<void>();
      syncService.cachedStatusRelease = Completer<void>();
      final desktopService = _FakeDesktopSubscriptionService(
        configured: false,
        checks: const [],
      );
      addTearDown(syncService.dispose);
      addTearDown(desktopService.dispose);

      final container = ProviderContainer(
        overrides: [
          entitlementNowProvider.overrideWithValue(() => now),
          currentUserProvider.overrideWithValue(_user('user-1')),
          subscriptionSyncServiceProvider.overrideWithValue(syncService),
          desktopSubscriptionServiceProvider.overrideWithValue(desktopService),
          debugProHonoredProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      final statuses = <SubscriptionStatus>[];
      final subscription = container.listen(
        subscriptionStatusProvider,
        (previous, current) => current.whenData(statuses.add),
        fireImmediately: true,
      );
      addTearDown(subscription.close);

      await syncService.cachedStatusStarted!.future;
      syncService.emit(
        SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'trial',
          status: SubscriptionPlanStatus.active,
          trialExpiresAt: now.add(const Duration(days: 3)),
          verification: EntitlementVerification.server,
        ),
      );
      syncService.cachedStatusRelease!.complete();

      await _waitUntil(
        () => statuses.any((status) => status.planId == 'trial'),
      );
      expect(statuses.last.effectivelyProAt(now), isTrue);
    },
  );

  test('unknown desktop refresh clears stale store verification', () async {
    PlatformUI.debugIsDesktopOverride = true;
    AppConfig.debugApplePureByokOverride = false;
    addTearDown(() {
      PlatformUI.debugIsDesktopOverride = null;
      AppConfig.debugApplePureByokOverride = null;
    });

    final now = DateTime.utc(2026, 7, 19, 12);
    final supabase = SupabaseClient('https://example.supabase.co', 'anon-key');
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final serverFree = SubscriptionStatus.free(
      userId: 'user-1',
      verification: EntitlementVerification.server,
    );
    final syncService = _FakeSubscriptionSyncService(
      supabase,
      db,
      cached: SubscriptionStatus.free(
        userId: 'user-1',
        verification: EntitlementVerification.cached,
      ),
      synced: serverFree,
    );
    final desktopService = _FakeDesktopSubscriptionService(
      configured: true,
      checks: [
        SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 30)),
          verification: EntitlementVerification.store,
        ),
        SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.unknown,
        ),
      ],
    );
    addTearDown(syncService.dispose);
    addTearDown(desktopService.dispose);

    final container = ProviderContainer(
      overrides: [
        entitlementNowProvider.overrideWithValue(() => now),
        currentUserProvider.overrideWithValue(_user('user-1')),
        subscriptionSyncServiceProvider.overrideWithValue(syncService),
        desktopSubscriptionServiceProvider.overrideWithValue(desktopService),
        debugProHonoredProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final statuses = <SubscriptionStatus>[];
    final subscription = container.listen(
      subscriptionStatusProvider,
      (previous, current) => current.whenData(statuses.add),
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    await _waitUntil(
      () => statuses.any(
        (status) =>
            status.planId == 'pro_monthly' &&
            status.verification == EntitlementVerification.reconciled,
      ),
    );
    syncService.emit(serverFree);
    await _waitUntil(() => desktopService.checkCount >= 2);
    await _waitUntil(
      () => statuses.last.verification == EntitlementVerification.unknown,
    );

    expect(statuses.last.effectivelyProAt(now), isFalse);
    expect(statuses.last.canConfirmEntitlementDenial, isFalse);
  });

  test('unconfigured desktop applies pre-P134 no-store policy', () async {
    PlatformUI.debugIsDesktopOverride = true;
    AppConfig.debugApplePureByokOverride = false;
    addTearDown(() {
      PlatformUI.debugIsDesktopOverride = null;
      AppConfig.debugApplePureByokOverride = null;
    });

    final now = DateTime.utc(2026, 7, 19, 12);
    final supabase = SupabaseClient('https://example.supabase.co', 'anon-key');
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final syncService = _FakeSubscriptionSyncService(
      supabase,
      db,
      cached: SubscriptionStatus.free(
        userId: 'user-1',
        verification: EntitlementVerification.cached,
      ),
      synced: const SubscriptionStatus(
        userId: 'user-1',
        isPro: true,
        planId: 'pro_monthly',
        status: SubscriptionPlanStatus.active,
        verification: EntitlementVerification.server,
      ),
    );
    final desktopService = _FakeDesktopSubscriptionService(
      configured: false,
      checks: const [],
    );
    addTearDown(syncService.dispose);
    addTearDown(desktopService.dispose);

    final container = ProviderContainer(
      overrides: [
        entitlementNowProvider.overrideWithValue(() => now),
        currentUserProvider.overrideWithValue(_user('user-1')),
        subscriptionSyncServiceProvider.overrideWithValue(syncService),
        desktopSubscriptionServiceProvider.overrideWithValue(desktopService),
        debugProHonoredProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final statuses = <SubscriptionStatus>[];
    final subscription = container.listen(
      subscriptionStatusProvider,
      (previous, current) => current.whenData(statuses.add),
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    await _waitUntil(
      () =>
          statuses.isNotEmpty &&
          statuses.last.verification == EntitlementVerification.unknown,
    );
    expect(statuses.last.effectivelyProAt(now), isFalse);

    syncService.emit(
      SubscriptionStatus(
        userId: 'user-1',
        isPro: true,
        planId: 'promo',
        status: SubscriptionPlanStatus.active,
        hasPromoAccess: true,
        promoAccessExpiresAt: now.add(const Duration(days: 5)),
        verification: EntitlementVerification.server,
      ),
    );
    await _waitUntil(() => statuses.last.planId == 'promo');

    expect(statuses.last.effectivelyProAt(now), isTrue);
    expect(statuses.last.verification, EntitlementVerification.server);
    expect(desktopService.checkCount, 0);
  });

  test('sign-out cannot inherit the previous account cached grant', () async {
    PlatformUI.debugIsDesktopOverride = false;
    AppConfig.debugApplePureByokOverride = false;
    addTearDown(() {
      PlatformUI.debugIsDesktopOverride = null;
      AppConfig.debugApplePureByokOverride = null;
    });

    final now = DateTime.utc(2026, 7, 19, 12);
    final supabase = SupabaseClient('https://example.supabase.co', 'anon-key');
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final userState = StateProvider<User?>((_) => _user('user-a'));
    final accountTrial = SubscriptionStatus(
      userId: 'user-a',
      isPro: true,
      planId: 'trial',
      status: SubscriptionPlanStatus.active,
      trialExpiresAt: now.add(const Duration(days: 5)),
      verification: EntitlementVerification.server,
    );
    final syncService = _FakeSubscriptionSyncService(
      supabase,
      db,
      cached: accountTrial.copyWith(
        verification: EntitlementVerification.cached,
      ),
      synced: accountTrial,
    );
    final revenueCat = _FakeRevenueCatService(supabase);
    addTearDown(syncService.dispose);
    addTearDown(revenueCat.dispose);

    final container = ProviderContainer(
      overrides: [
        entitlementNowProvider.overrideWithValue(() => now),
        currentUserProvider.overrideWith((ref) => ref.watch(userState)),
        subscriptionSyncServiceProvider.overrideWithValue(syncService),
        revenueCatServiceProvider.overrideWithValue(revenueCat),
        debugProHonoredProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final statuses = <SubscriptionStatus>[];
    final subscription = container.listen(
      subscriptionStatusProvider,
      (previous, current) => current.whenData(statuses.add),
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    await _waitUntil(
      () => statuses.isNotEmpty && statuses.last.effectivelyProAt(now),
      state: 'signed-in cached trial',
    );
    container.read(userState.notifier).state = null;
    await _waitUntil(
      () =>
          statuses.last.userId == null &&
          statuses.last.verification == EntitlementVerification.unknown,
      state: 'signed-out unknown status',
    );

    expect(statuses.last.effectivelyProAt(now), isFalse);
    expect(statuses.last.canConfirmEntitlementDenial, isFalse);
  });

  test('account switch ignores late prior-account source emissions', () async {
    PlatformUI.debugIsDesktopOverride = false;
    AppConfig.debugApplePureByokOverride = false;
    addTearDown(() {
      PlatformUI.debugIsDesktopOverride = null;
      AppConfig.debugApplePureByokOverride = null;
    });

    final now = DateTime.utc(2026, 7, 19, 12);
    final supabase = SupabaseClient('https://example.supabase.co', 'anon-key');
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final userState = StateProvider<User?>((_) => _user('user-a'));
    final syncService = _FakeSubscriptionSyncService(
      supabase,
      db,
      cached: SubscriptionStatus.free(
        userId: 'user-a',
        verification: EntitlementVerification.cached,
      ),
      synced: SubscriptionStatus.free(
        userId: 'user-a',
        verification: EntitlementVerification.server,
      ),
    );
    final revenueCat = _FakeRevenueCatService(supabase);
    addTearDown(syncService.dispose);
    addTearDown(revenueCat.dispose);

    final container = ProviderContainer(
      overrides: [
        entitlementNowProvider.overrideWithValue(() => now),
        currentUserProvider.overrideWith((ref) => ref.watch(userState)),
        subscriptionSyncServiceProvider.overrideWithValue(syncService),
        revenueCatServiceProvider.overrideWithValue(revenueCat),
        debugProHonoredProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final statuses = <SubscriptionStatus>[];
    final subscription = container.listen(
      subscriptionStatusProvider,
      (previous, current) => current.whenData(statuses.add),
      fireImmediately: true,
    );
    addTearDown(subscription.close);
    await _waitUntil(
      () => statuses.isNotEmpty,
      state: 'initial account status',
    );

    syncService.cached = SubscriptionStatus.free(
      userId: 'user-b',
      verification: EntitlementVerification.cached,
    );
    syncService.synced = SubscriptionStatus.free(
      userId: 'user-b',
      verification: EntitlementVerification.server,
    );
    container.read(userState.notifier).state = _user('user-b');
    await _waitUntil(
      () => statuses.last.userId == 'user-b' && !statuses.last.isPro,
      state: 'new account free status',
    );

    final switchIndex = statuses.length;
    syncService.emit(
      SubscriptionStatus(
        userId: 'user-a',
        isPro: true,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
        trialExpiresAt: now.add(const Duration(days: 5)),
        verification: EntitlementVerification.server,
      ),
    );
    revenueCat.emit(
      const SubscriptionStatus(
        userId: 'user-a',
        isPro: true,
        planId: 'pro_yearly',
        status: SubscriptionPlanStatus.active,
        verification: EntitlementVerification.store,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(
      statuses
          .skip(switchIndex)
          .where((status) => status.effectivelyProAt(now)),
      isEmpty,
    );

    syncService.emit(
      SubscriptionStatus(
        userId: 'user-b',
        isPro: true,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
        trialExpiresAt: now.add(const Duration(days: 5)),
        verification: EntitlementVerification.server,
      ),
    );
    await _waitUntil(
      () => statuses.last.userId == 'user-b' && statuses.last.planId == 'trial',
      state: 'current account trial status',
    );
    expect(statuses.last.effectivelyProAt(now), isTrue);
  });
}
