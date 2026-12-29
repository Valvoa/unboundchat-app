// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:flutter/widgets.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/sync_scheduler.dart';

import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/failure_diagnostics.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/services/sync/sync_types.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/deployment_fixtures.dart';

class _Auth extends Mock implements SyncAuthService {}

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  testWidgets('salt read survives auth snapshot and readiness delivery', (
    tester,
  ) async {
    final states = StreamController<SyncAuthState>();
    addTearDown(states.close);
    final auth = _Auth();
    when(() => auth.isAuthenticated).thenReturn(true);
    when(() => auth.getStoredSalt()).thenAnswer((_) async => Uint8List(16));
    final container = ProviderContainer(
      overrides: [
        syncAuthProvider.overrideWithValue(auth),
        syncAuthStateProvider.overrideWith((_) => states.stream),
        syncAccessDecisionProvider.overrideWithValue(
          EntitlementDecision.unknown,
        ),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
      ],
    );
    addTearDown(container.dispose);
    container.listen(hasSyncSaltProvider, (_, _) {});
    await tester.pump();
    states.add(SyncAuthState.unauthenticated);
    await tester.pump();
    states.add(SyncAuthState.authenticated);
    await tester.pump();
    states.add(SyncAuthState.ready);
    await tester.pump();
    expect(container.read(hasSyncSaltProvider).value, isTrue);
    verify(() => auth.getStoredSalt()).called(1);
  });

  for (final code in [
    AppErrorCode.syncCloudBootstrapRefused,
    AppErrorCode.syncCloudPermissionDenied,
  ]) {
    testWidgets('salt check does not retry stable refusal $code', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var calls = 0;
      final auth = _Auth();
      when(() => auth.isAuthenticated).thenReturn(true);
      when(() => auth.getStoredSalt()).thenAnswer((_) async {
        calls++;
        throw code == AppErrorCode.syncCloudBootstrapRefused
            ? const FailureDiagnostic(
                reason: 'bootstrap_refused',
                errorCode: AppErrorCode.syncCloudBootstrapRefused,
              )
            : const SyncEncryptionIdentityDenied(
                'entitlement',
                SyncAuthService.syncRequiresSubscriptionErrorCode,
              );
      });
      final container = ProviderContainer(
        overrides: [
          syncAccessDecisionProvider.overrideWithValue(
            EntitlementDecision.denied,
          ),
          syncAuthStateProvider.overrideWithValue(
            const AsyncData(SyncAuthState.authenticated),
          ),
          syncAuthProvider.overrideWithValue(auth),
          networkStatusProvider.overrideWith((_) => NetworkStatus.online),
        ],
      );
      addTearDown(container.dispose);
      container.listen(hasSyncSaltProvider, (_, _) {});
      await tester.pump(const Duration(milliseconds: 1));
      expect(container.read(hasSyncSaltProvider).hasError, isTrue);
      for (final seconds in [30, 60, 120, 240, 900]) {
        await tester.pump(Duration(seconds: seconds));
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(calls, 1);
      expect(
        logs.where(
          (line) =>
              line.contains('event=sync.encryption_identity.failed') &&
              line.contains('step=salt_check') &&
              line.contains('errorCode=$code'),
        ),
        hasLength(1),
      );
    });
  }

  for (final reason in [
    'bootstrap_refused',
    'bootstrap_retry_backoff',
    'remote_database_busy',
    '55P03',
    'unclassified_denial',
  ]) {
    testWidgets('temporary $reason retains bounded salt retry', (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var calls = 0;
      var cloudCalls = 0;
      final auth = _Auth();
      when(() => auth.isAuthenticated).thenReturn(true);
      when(() => auth.getStoredSalt()).thenAnswer((_) async {
        calls++;
        if (reason == 'unclassified_denial') {
          throw const SyncEncryptionIdentityDenied(
            'unclassified',
            SyncAuthService.syncRequiresSubscriptionErrorCode,
          );
        }
        if (reason == '55P03') {
          throw const PostgrestException(message: 'synthetic', code: '55P03');
        }
        throw FailureDiagnostic(
          reason: reason,
          errorCode: reason == 'remote_database_busy'
              ? AppErrorCode.remoteDatabaseBusy
              : AppErrorCode.syncCloudBootstrapRefused,
        );
      });
      when(() => auth.getCloudAccountState()).thenAnswer((_) async {
        cloudCalls++;
        if (reason == '55P03') {
          throw const PostgrestException(message: 'synthetic', code: '55P03');
        }
        throw FailureDiagnostic(
          reason: reason,
          errorCode: reason == 'remote_database_busy'
              ? AppErrorCode.remoteDatabaseBusy
              : AppErrorCode.syncCloudBootstrapRefused,
        );
      });
      final container = ProviderContainer(
        overrides: [
          syncAuthProvider.overrideWithValue(auth),
          syncAuthStateProvider.overrideWithValue(
            const AsyncData(SyncAuthState.authenticated),
          ),
          syncAccessDecisionProvider.overrideWithValue(
            EntitlementDecision.unknown,
          ),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
      );
      addTearDown(container.dispose);
      container.listen(hasSyncSaltProvider, (_, _) {});
      container.listen(syncCloudAccountStateProvider, (_, _) {});
      await tester.pump(const Duration(milliseconds: 1));
      for (final seconds in [30, 60, 120, 240, 900]) {
        await tester.pump(Duration(seconds: seconds));
        await tester.pump(const Duration(milliseconds: 1));
      }
      expect(calls, 5);
      expect(cloudCalls, 5);
      expect(
        logs.where(
          (l) =>
              l.contains('step=salt_check') &&
              l.contains(
                reason == '55P03'
                    ? 'errorCode=unknown_sync'
                    : reason == 'remote_database_busy'
                    ? 'errorCode=remote_database_busy'
                    : reason == 'unclassified_denial'
                    ? 'errorCode=sync_cloud_permission_denied'
                    : 'errorCode=sync_cloud_bootstrap_refused',
              ),
        ),
        hasLength(5),
      );
    });
  }
  for (final trigger in [
    'purchase',
    'promo',
    'grant',
    'sign_in',
    'account_switch',
    'partition_switch',
    'resume',
  ]) {
    testWidgets('$trigger restarts stopped salt and cloud probes', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var access = EntitlementDecision.denied;
      var recovered = false;
      var state = SyncAuthState.authenticated;
      final identityAuth = _Auth();
      final auth = _Auth();
      when(
        () => auth.isAuthenticated,
      ).thenAnswer((_) => state == SyncAuthState.authenticated);
      when(() => auth.getStoredSalt()).thenAnswer((_) async {
        if (!recovered) {
          throw const FailureDiagnostic(
            reason: 'bootstrap_refused',
            errorCode: AppErrorCode.syncCloudBootstrapRefused,
          );
        }
        return Uint8List(16);
      });
      when(() => auth.getCloudAccountState()).thenAnswer((_) async {
        if (!recovered) {
          throw const FailureDiagnostic(
            reason: 'bootstrap_refused',
            errorCode: AppErrorCode.syncCloudBootstrapRefused,
          );
        }
        return SyncCloudAccountState.current;
      });
      final schedulerProvider = Provider<SyncScheduler>(
        (ref) => SyncScheduler(ref),
      );
      final container = ProviderContainer(
        overrides: [
          syncAuthProvider.overrideWith(
            (ref) => recovered ? identityAuth : auth,
          ),
          syncAuthStateProvider.overrideWith((ref) => Stream.value(state)),
          syncAccessDecisionProvider.overrideWith((ref) => access),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          isSyncReadyProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('first'));
      container.listen(hasSyncSaltProvider, (_, _) {});
      container.listen(syncCloudAccountStateProvider, (_, _) {});
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(minutes: 20));
      expect(container.read(hasSyncSaltProvider).hasError, isTrue);
      expect(
        logs.where(
          (l) =>
              l.contains('step=salt_check') &&
              l.contains('errorCode=sync_cloud_bootstrap_refused'),
        ),
        hasLength(1),
      );
      recovered = true;
      switch (trigger) {
        case 'purchase' || 'promo' || 'grant':
          access = EntitlementDecision.granted;
          container.invalidate(syncAccessDecisionProvider);
        case 'sign_in':
          state = SyncAuthState.unauthenticated;
          container.invalidate(syncAuthStateProvider);
          await tester.pump(const Duration(milliseconds: 1));
          state = SyncAuthState.authenticated;
          container.invalidate(syncAuthStateProvider);
        case 'account_switch':
          when(() => identityAuth.isAuthenticated).thenReturn(true);
          when(
            () => identityAuth.getStoredSalt(),
          ).thenAnswer((_) async => Uint8List(16));
          when(
            () => identityAuth.getCloudAccountState(),
          ).thenAnswer((_) async => SyncCloudAccountState.current);
          container.invalidate(syncAuthProvider);
        case 'partition_switch':
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(LocalDataIdentity.authenticated('second'));
        case 'resume':
          container
              .read(schedulerProvider)
              .didChangeAppLifecycleState(AppLifecycleState.resumed);
      }
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(milliseconds: 1));
      expect(container.read(hasSyncSaltProvider).value, isTrue);
      expect(
        container.read(syncCloudAccountStateProvider).value,
        SyncCloudAccountState.current,
      );
      expect(
        logs.where(
          (l) =>
              l.contains('step=salt_check') &&
              l.contains('event=sync.encryption_identity.ok'),
        ),
        hasLength(1),
      );
    });
  }

  test('salt retry policy distinguishes denial from transport failures', () {
    expect(
      syncProbeRetry(
        0,
        const PostgrestException(message: 'synthetic', code: '42501'),
      ),
      const Duration(seconds: 30),
    );
    expect(
      syncProbeRetry(
        0,
        const SyncReasonException(SyncStatusReason.serverWriteDenied),
      ),
      isNull,
    );
    expect(
      syncProbeRetry(
        0,
        const SyncReasonException(SyncStatusReason.networkErrorWillRetry),
      ),
      const Duration(seconds: 30),
    );
  });

  test(
    'salt retry needs explicit refusal evidence beyond a permission code',
    () {
      for (final reason in ['entitlement', 'client_upgrade']) {
        expect(
          syncProbeRetry(
            0,
            SyncEncryptionIdentityDenied(
              reason,
              SyncAuthService.syncRequiresSubscriptionErrorCode,
            ),
          ),
          isNull,
        );
      }
      for (final code in [
        AppErrorCode.syncCloudPermissionDenied,
        AppErrorCode.syncAuthProfilePermissionDenied,
      ]) {
        expect(
          syncProbeRetry(
            0,
            FailureDiagnostic(reason: 'permission_denied', errorCode: code),
          ),
          const Duration(seconds: 30),
        );
      }
    },
  );

  test('salt retry policy keeps timeout outcomes retryable', () {
    expect(
      syncProbeRetry(0, TimeoutException('synthetic')),
      const Duration(seconds: 30),
    );
  });

  testWidgets('offline salt and cloud probes pause, then resume once', (
    tester,
  ) async {
    var network = NetworkStatus.offline;
    var saltCalls = 0;
    var cloudCalls = 0;
    final auth = _Auth();
    when(() => auth.isAuthenticated).thenReturn(true);
    when(() => auth.getStoredSalt()).thenAnswer((_) async {
      saltCalls++;
      return Uint8List(16);
    });
    when(() => auth.getCloudAccountState()).thenAnswer((_) async {
      cloudCalls++;
      return SyncCloudAccountState.current;
    });
    final container = ProviderContainer(
      overrides: [
        syncAccessDecisionProvider.overrideWithValue(
          EntitlementDecision.unknown,
        ),
        syncAuthStateProvider.overrideWithValue(
          const AsyncData(SyncAuthState.authenticated),
        ),
        syncAuthProvider.overrideWithValue(auth),
        networkStatusProvider.overrideWith((_) => network),
      ],
    );
    addTearDown(container.dispose);
    container.listen(hasSyncSaltProvider, (_, _) {});
    container.listen(syncCloudAccountStateProvider, (_, _) {});
    await tester.pump(const Duration(hours: 1));
    expect(saltCalls, 0);
    expect(cloudCalls, 0);
    expect(container.read(hasSyncSaltProvider).hasValue, isFalse);
    network = NetworkStatus.online;
    container.invalidate(networkStatusProvider);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 1));
    expect(saltCalls, 1);
    expect(cloudCalls, 1);
    expect(container.read(hasSyncSaltProvider).value, isTrue);
  });

  testWidgets('failed salt stays unknown, retries slowly and stops offline', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var network = NetworkStatus.online;
    var calls = 0;
    final auth = _Auth();
    when(() => auth.isAuthenticated).thenReturn(true);
    when(() => auth.getStoredSalt()).thenAnswer((_) async {
      calls++;
      throw const SyncReasonException(SyncStatusReason.networkErrorWillRetry);
    });
    final container = ProviderContainer(
      overrides: [
        syncAccessDecisionProvider.overrideWithValue(
          EntitlementDecision.unknown,
        ),
        syncAuthStateProvider.overrideWithValue(
          const AsyncData(SyncAuthState.authenticated),
        ),
        syncAuthProvider.overrideWithValue(auth),
        networkStatusProvider.overrideWith((_) => network),
      ],
    );
    addTearDown(container.dispose);
    container.listen(hasSyncSaltProvider, (_, _) {});
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(seconds: 29));
    expect(calls, 1);
    expect(container.read(hasSyncSaltProvider).hasValue, isFalse);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 1));
    expect(calls, 2);
    network = NetworkStatus.offline;
    container.invalidate(networkStatusProvider);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(hours: 1));
    expect(calls, 2);
    expect(container.read(hasSyncSaltProvider).hasValue, isFalse);
    network = NetworkStatus.online;
    container.invalidate(networkStatusProvider);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump(const Duration(milliseconds: 1));
    expect(calls, 3);
    // Retry budget is finite even if the network keeps claiming to be up.
    for (final seconds in [30, 60, 120, 240, 900]) {
      await tester.pump(Duration(seconds: seconds));
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(calls, 7);
    expect(
      logs.where(
        (line) =>
            line.contains('event=sync.encryption_identity.failed') &&
            line.contains('step=salt_check') &&
            line.contains('errorCode=network_error_will_retry'),
      ),
      hasLength(7),
    );
  });
}
