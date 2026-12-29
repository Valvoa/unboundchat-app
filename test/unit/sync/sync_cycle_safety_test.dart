// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart'
    show EntitlementDecision;
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/sync_fixtures.dart';
import '../../helpers/test_database.dart';

class _Harness {
  const _Harness({
    required this.service,
    required this.db,
    required this.adapter,
    required this.auth,
  });

  final SyncService service;
  final AppDatabase db;
  final FakeSupabaseAdapter adapter;
  final MockSyncAuthService auth;
}

Future<_Harness> _buildHarness({
  SyncTimeouts timeouts = const SyncTimeouts(),
  bool Function()? reconciliationPending,
}) async {
  final db = createTestDatabase();
  final encryption = await initTestEncryption();
  final server = FakeSyncServer.entitled();
  final client = server.newClient(userId: 'cycle-safety-user');
  final adapter = FakeSupabaseAdapter(
    client,
    userEmail: 'cycle-safety-user@example.test',
  );
  final auth = MockSyncAuthService();

  when(() => auth.userId).thenReturn('cycle-safety-user');
  when(() => auth.isAuthenticated).thenReturn(true);
  when(() => auth.userEmail).thenReturn('cycle-safety-user@example.test');
  when(
    () => auth.getCloudAccountState(),
  ).thenAnswer((_) async => SyncCloudAccountState.current);
  when(
    () => auth.handleCloudAccountWiped(authority: any(named: 'authority')),
  ).thenAnswer((_) async {});
  when(() => auth.resetFailedDecryptionAttempts()).thenAnswer((_) async {});
  when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
  when(() => auth.ensureCurrentResetGeneration()).thenAnswer((_) async => true);
  when(() => auth.bootstrapCiphertextSession()).thenAnswer((_) async => true);
  when(() => auth.isArgon2idSyncWriteEnabled()).thenAnswer((_) async => false);
  when(
    () => auth.beginArgon2idSyncCiphertextMigration(),
  ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
  when(
    () => auth.beginAadSyncCiphertextMigration(),
  ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
  when(
    () => auth.ensureCurrentResetGeneration(signOutOnMismatch: false),
  ).thenAnswer((_) async => true);
  when(() => auth.getVerifier()).thenAnswer((_) async => null);
  when(
    () => auth.storeVerifier(
      ciphertext: any(named: 'ciphertext'),
      nonce: any(named: 'nonce'),
    ),
  ).thenAnswer((_) async => null);
  when(() => auth.authStateStream).thenAnswer((_) => const Stream.empty());

  final service = SyncService(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: SyncQueueManager(db),
    batteryService: BatteryService(),
    healthMonitor: SyncHealthMonitor(),
    sentry: SentryService(analytics: AnalyticsService()),
    supabase: adapter,
    ownershipGuard: SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated('cycle-safety-user'),
      currentSupabaseUserId: () => 'cycle-safety-user',
    ),
    syncWriteAccess: () => EntitlementDecision.granted,
    reconciliationPending: reconciliationPending,
    timeouts: timeouts,
  );

  return _Harness(service: service, db: db, adapter: adapter, auth: auth);
}

Future<void> _disposeHarness(_Harness harness) async {
  await harness.service.unsubscribeFromRealtime();
  await harness.adapter.auth.let((auth) => (auth as dynamic).dispose());
  await harness.db.close();
}

Future<void> _expectNextSyncCanProceed(_Harness harness) async {
  expect(harness.service.isSyncing, isFalse);
  final result = await harness.service.sync();
  expect(result.error, isNot(SyncBlockReason.alreadyInProgress));
  expect(result.success, isTrue, reason: result.error);
}

extension _Let<T> on T {
  R let<R>(R Function(T) callback) => callback(this);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'initial-choice fence blocks scheduled, realtime and reconnect work until completion',
    () async {
      final harness = await _buildHarness();
      addTearDown(() => _disposeHarness(harness));
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await harness.adapter.client.writeProfile({'id': 'cycle-safety-user'});
      expect(await harness.service.subscribeToRealtimeUpdates(), isTrue);
      await harness.service.beginInitialSyncReconciliation();
      expect(harness.service.isReady, isFalse);
      // Cancelling/disposing the choice releases database quiescence, not sync.
      harness.service.endDatabaseRestore();
      expect(harness.service.isReady, isFalse);
      expect(await harness.service.subscribeToRealtimeUpdates(), isFalse);
      expect(
        logs.join('\n'),
        contains(
          'event=sync.realtime_subscribe.blocked reason=initial_reconciliation',
        ),
      );
      final blocked = await harness.service.sync();
      expect(blocked.success, isFalse);
      verifyNever(() => harness.auth.bootstrapCiphertextSession());
      await harness.adapter.client.incrementSyncVersion();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await harness.db.select(harness.db.conversations).get(), isEmpty);
      expect(logs.join('\n'), isNot(contains('event=sync.pull.started')));
      harness.service.completeInitialSyncReconciliation();
      expect(harness.service.isReady, isTrue);
      expect(await harness.service.subscribeToRealtimeUpdates(), isTrue);
    },
  );

  test(
    'a replacement engine honors the live account reconciliation fence',
    () async {
      var pending = true;
      final harness = await _buildHarness(reconciliationPending: () => pending);
      addTearDown(() => _disposeHarness(harness));
      expect(harness.service.isReady, isFalse);
      expect(await harness.service.subscribeToRealtimeUpdates(), isFalse);
      pending = false;
      expect(harness.service.isReady, isTrue);
    },
  );

  group('SyncService cycle lock ownership', () {
    test('releases the lock when ciphertext bootstrap returns false', () async {
      final harness = await _buildHarness();
      addTearDown(() => _disposeHarness(harness));
      var bootstrapCalls = 0;
      when(() => harness.auth.bootstrapCiphertextSession()).thenAnswer((
        _,
      ) async {
        bootstrapCalls++;
        return bootstrapCalls > 1;
      });

      final first = await harness.service.sync();

      expect(first.reason, SyncStatusReason.accountValidityCheckFailed);
      await _expectNextSyncCanProceed(harness);
    });

    test('releases the lock when ciphertext bootstrap throws', () async {
      final harness = await _buildHarness();
      addTearDown(() => _disposeHarness(harness));
      var bootstrapCalls = 0;
      when(() => harness.auth.bootstrapCiphertextSession()).thenAnswer((
        _,
      ) async {
        bootstrapCalls++;
        if (bootstrapCalls == 1) {
          throw StateError('bootstrap exploded');
        }
        return true;
      });

      final first = await harness.service.sync();

      expect(first.success, isFalse);
      expect(first.reason, SyncStatusReason.syncCapabilityBootstrapFailed);
      await _expectNextSyncCanProceed(harness);
    });

    test('releases the lock when account validation fails', () async {
      final harness = await _buildHarness();
      addTearDown(() => _disposeHarness(harness));
      var validationCalls = 0;
      when(() => harness.auth.getCloudAccountState()).thenAnswer((_) async {
        validationCalls++;
        if (validationCalls == 1) {
          throw StateError('validation exploded');
        }
        return SyncCloudAccountState.current;
      });

      final first = await harness.service.sync();

      expect(first.success, isFalse);
      expect(first.reason, SyncStatusReason.accountValidityCheckFailed);
      await _expectNextSyncCanProceed(harness);
    });

    test('releases the lock when the cycle body throws', () async {
      final harness = await _buildHarness();
      addTearDown(() => _disposeHarness(harness));
      var shouldThrow = true;
      harness.adapter.beforeV2Select = (table) {
        if (shouldThrow) {
          shouldThrow = false;
          throw StateError('cycle body exploded');
        }
      };

      final first = await harness.service.sync();

      expect(first.success, isFalse);
      expect(first.reason, SyncStatusReason.fullSyncFailed);
      await _expectNextSyncCanProceed(harness);
    });

    test('releases the lock after a successful cycle', () async {
      final harness = await _buildHarness();
      addTearDown(() => _disposeHarness(harness));

      final first = await harness.service.sync();

      expect(first.success, isTrue, reason: first.error);
      await _expectNextSyncCanProceed(harness);
    });
  });

  group('SyncService cycle watchdog', () {
    test('logs once after budget and does not change the result', () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final harness = await _buildHarness(
        timeouts: const SyncTimeouts(cycle: Duration(milliseconds: 10)),
      );
      addTearDown(() => _disposeHarness(harness));
      var delayed = false;
      harness.adapter.beforeSelect = (table) async {
        if (!delayed && table != 'user_sync_profiles') {
          delayed = true;
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
      };

      final result = await harness.service.sync();

      expect(result.success, isTrue, reason: result.error);
      final watchdogLines = logLines
          .where((line) => line.contains('event=sync.cycle.timed_out'))
          .toList();
      expect(watchdogLines, hasLength(1));
      expect(watchdogLines.single, contains('runRef='));
      expect(logLines.join('\n'), isNot(contains('runId=')));
      expect(watchdogLines.single, contains('budget=10'));
    });

    test('does not log for a cycle that finishes within budget', () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final harness = await _buildHarness(
        timeouts: const SyncTimeouts(cycle: Duration(seconds: 10)),
      );
      addTearDown(() => _disposeHarness(harness));

      final result = await harness.service.sync();

      expect(result.success, isTrue, reason: result.error);
      expect(
        logLines.where((line) => line.contains('event=sync.cycle.timed_out')),
        isEmpty,
      );
    });
  });
}
