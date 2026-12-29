// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import '../../../helpers/deployment_fixtures.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/subscription/device_management_service.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_sync_service.dart';

class _RecordingRevenueCatService extends RevenueCatService {
  _RecordingRevenueCatService(super.supabase);

  final preparedEvents = <AuthChangeEvent>[];
  final events = <AuthChangeEvent>[];

  @override
  void prepareForAuthStateChange(AuthState authState) {
    preparedEvents.add(authState.event);
  }

  @override
  Future<void> onAuthStateChange(AuthState authState) async {
    events.add(authState.event);
  }
}

class _RecordingSyncService extends SubscriptionSyncService {
  _RecordingSyncService(super.supabase, super.db);

  int subscribeCalls = 0;
  int unsubscribeCalls = 0;
  int clearCalls = 0;
  final clearedUserIds = <String?>[];
  Completer<void>? holdNextUnsubscribe;

  @override
  Future<void> subscribeToRealtimeUpdates() async {
    subscribeCalls++;
  }

  @override
  Future<void> unsubscribeFromRealtimeUpdates() async {
    unsubscribeCalls++;
    final hold = holdNextUnsubscribe;
    holdNextUnsubscribe = null;
    if (hold != null) await hold.future;
  }

  @override
  Future<void> clearCache({String? userId}) async {
    clearCalls++;
    clearedUserIds.add(userId);
  }
}

class _RecordingDeviceManagementService extends DeviceManagementService {
  _RecordingDeviceManagementService(super.supabase);

  int registerCalls = 0;
  Object? registrationError;

  @override
  Future<void> registerDevice() async {
    registerCalls++;
    final error = registrationError;
    if (error != null) throw error;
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

Session _session(String userId) {
  return Session(
    accessToken: 'test-token',
    tokenType: 'bearer',
    user: _user(userId),
  );
}

Future<void> _waitFor(bool Function() condition) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('Timed out waiting for auth lifecycle work');
}

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  test(
    'only identity changes rebind RevenueCat and subscription realtime',
    () async {
      final authStates = StreamController<AuthState>.broadcast();
      addTearDown(authStates.close);
      final supabase = SupabaseClient(
        'https://example.supabase.co',
        'anon-key',
      );
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final revenueCat = _RecordingRevenueCatService(supabase);
      final syncService = _RecordingSyncService(supabase, db);
      final devices = _RecordingDeviceManagementService(supabase);
      addTearDown(revenueCat.dispose);
      addTearDown(syncService.dispose);

      final container = ProviderContainer(
        overrides: [
          supabaseReadyProvider.overrideWithValue(true),
          supabaseAuthStateProvider.overrideWith((_) => authStates.stream),
          revenueCatServiceProvider.overrideWithValue(revenueCat),
          subscriptionSyncServiceProvider.overrideWithValue(syncService),
          deviceManagementServiceProvider.overrideWithValue(devices),
        ],
      );
      addTearDown(container.dispose);
      final lifecycle = container.listen<void>(
        subscriptionAuthLifecycleProvider,
        (previous, current) {},
        fireImmediately: true,
      );
      addTearDown(lifecycle.close);

      authStates.add(AuthState(AuthChangeEvent.signedIn, _session('user-a')));
      await _waitFor(() => revenueCat.events.length == 1);
      expect(syncService.subscribeCalls, 1);

      authStates.add(
        AuthState(AuthChangeEvent.tokenRefreshed, _session('user-a')),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(revenueCat.events.length, 1);
      expect(syncService.subscribeCalls, 1);

      authStates.add(AuthState(AuthChangeEvent.signedIn, _session('user-b')));
      await _waitFor(() => revenueCat.events.length == 2);
      await _waitFor(() => devices.registerCalls == 2);
      expect(syncService.subscribeCalls, 2);
      expect(devices.registerCalls, 2);

      authStates.add(const AuthState(AuthChangeEvent.signedOut, null));
      await _waitFor(() => syncService.unsubscribeCalls == 1);
      expect(revenueCat.events.length, 3);
      expect(revenueCat.preparedEvents, [
        AuthChangeEvent.signedIn,
        AuthChangeEvent.signedIn,
        AuthChangeEvent.signedOut,
      ]);
      expect(syncService.unsubscribeCalls, 1);
      expect(syncService.clearedUserIds, isEmpty);
      expect(syncService.clearCalls, 0);
    },
  );

  test('new sign-in cannot be overtaken by deferred sign-out work', () async {
    final authStates = StreamController<AuthState>.broadcast();
    addTearDown(authStates.close);
    final supabase = SupabaseClient('https://example.supabase.co', 'anon-key');
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final revenueCat = _RecordingRevenueCatService(supabase);
    final syncService = _RecordingSyncService(supabase, db);
    final devices = _RecordingDeviceManagementService(supabase);
    addTearDown(revenueCat.dispose);
    addTearDown(syncService.dispose);
    final holdUnsubscribe = Completer<void>();
    syncService.holdNextUnsubscribe = holdUnsubscribe;

    final container = ProviderContainer(
      overrides: [
        supabaseReadyProvider.overrideWithValue(true),
        supabaseAuthStateProvider.overrideWith((_) => authStates.stream),
        revenueCatServiceProvider.overrideWithValue(revenueCat),
        subscriptionSyncServiceProvider.overrideWithValue(syncService),
        deviceManagementServiceProvider.overrideWithValue(devices),
      ],
    );
    addTearDown(container.dispose);
    final lifecycle = container.listen<void>(
      subscriptionAuthLifecycleProvider,
      (previous, current) {},
      fireImmediately: true,
    );
    addTearDown(lifecycle.close);

    authStates.add(AuthState(AuthChangeEvent.signedIn, _session('user-a')));
    await _waitFor(() => revenueCat.events.length == 1);
    authStates.add(const AuthState(AuthChangeEvent.signedOut, null));
    await _waitFor(() => syncService.unsubscribeCalls == 1);
    authStates.add(AuthState(AuthChangeEvent.signedIn, _session('user-b')));
    await _waitFor(() => revenueCat.events.length == 3);

    holdUnsubscribe.complete();
    await _waitFor(() => syncService.subscribeCalls == 2);
    await _waitFor(() => devices.registerCalls == 2);
    expect(syncService.clearedUserIds, isEmpty);
    expect(syncService.clearCalls, 0);

    expect(revenueCat.events, [
      AuthChangeEvent.signedIn,
      AuthChangeEvent.signedOut,
      AuthChangeEvent.signedIn,
    ]);
    expect(devices.registerCalls, 2);
  });

  test(
    'device registration failure never blocks signed-in subscription setup',
    () async {
      final authStates = StreamController<AuthState>.broadcast();
      addTearDown(authStates.close);
      final supabase = SupabaseClient(
        'https://example.supabase.co',
        'anon-key',
      );
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final revenueCat = _RecordingRevenueCatService(supabase);
      final syncService = _RecordingSyncService(supabase, db);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final devices = _RecordingDeviceManagementService(supabase)
        ..registrationError = StateError('registration failed');
      addTearDown(revenueCat.dispose);
      addTearDown(syncService.dispose);

      final container = ProviderContainer(
        overrides: [
          supabaseReadyProvider.overrideWithValue(true),
          supabaseAuthStateProvider.overrideWith((_) => authStates.stream),
          revenueCatServiceProvider.overrideWithValue(revenueCat),
          subscriptionSyncServiceProvider.overrideWithValue(syncService),
          deviceManagementServiceProvider.overrideWithValue(devices),
        ],
      );
      addTearDown(container.dispose);
      final lifecycle = container.listen<void>(
        subscriptionAuthLifecycleProvider,
        (previous, current) {},
        fireImmediately: true,
      );
      addTearDown(lifecycle.close);

      authStates.add(AuthState(AuthChangeEvent.signedIn, _session('user-a')));
      await _waitFor(() => devices.registerCalls == 1);

      expect(devices.registerCalls, 1);
      expect(revenueCat.events, [AuthChangeEvent.signedIn]);
      expect(syncService.subscribeCalls, 1);
      expect(
        logs.join(),
        contains('errorCode=subscription_device_registration_failed'),
      );
    },
  );
}
