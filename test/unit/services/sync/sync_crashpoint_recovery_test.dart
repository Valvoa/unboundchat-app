// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show SyncOperation;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

final class _SyncHarness {
  _SyncHarness({
    required this.service,
    required this.database,
    required this.server,
    required this.adapter,
    required this.auth,
    required this.encryption,
    required this.queue,
  });

  final SyncService service;
  final AppDatabase database;
  final FakeSyncServer server;
  final FakeSupabaseAdapter adapter;
  final MockSyncAuthService auth;
  final SyncEncryptionService encryption;
  final SyncQueueManager queue;

  Future<void> dispose() async {
    await service.unsubscribeFromRealtime();
    await adapter.auth.let((auth) => (auth as dynamic).dispose());
    await database.close();
  }
}

extension _Let<T> on T {
  R let<R>(R Function(T value) action) => action(this);
}

Future<_SyncHarness> _createHarness({
  String? sessionUserId = 'user-abc',
  SyncCiphertextMigrationDisposition disposition =
      SyncCiphertextMigrationDisposition.disabled,
}) async {
  const ownerUserId = 'user-abc';
  final database = createTestDatabase();
  final encryption = await initTestEncryption();
  final server = FakeSyncServer.entitled();
  final client = server.newClient(userId: ownerUserId);
  final adapter = FakeSupabaseAdapter(
    client,
    userEmail: '$ownerUserId@test.com',
  );
  final auth = MockSyncAuthService();
  when(() => auth.userId).thenReturn(ownerUserId);
  when(() => auth.isAuthenticated).thenReturn(true);
  when(() => auth.userEmail).thenReturn('$ownerUserId@test.com');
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
  ).thenAnswer((_) async => disposition);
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

  final queue = SyncQueueManager(database);
  final service = SyncService(
    db: database,
    encryption: encryption,
    auth: auth,
    queueManager: queue,
    batteryService: BatteryService(),
    healthMonitor: SyncHealthMonitor(),
    sentry: SentryService(analytics: AnalyticsService()),
    supabase: adapter,
    ownershipGuard: SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated(ownerUserId),
      currentSupabaseUserId: () => sessionUserId,
    ),
  );
  return _SyncHarness(
    service: service,
    database: database,
    server: server,
    adapter: adapter,
    auth: auth,
    encryption: encryption,
    queue: queue,
  );
}

Future<Conversation> _queueConversation(_SyncHarness harness) async {
  final conversation = await insertTestConversation(
    harness.database,
    title: 'must survive blocked sync',
  );
  await (harness.database.update(harness.database.conversations)
        ..where((row) => row.id.equals(conversation.id)))
      .write(const ConversationsCompanion(pendingSync: Value(true)));
  await harness.queue.enqueueConversation(
    conversationId: conversation.id,
    operation: SyncOperation.create,
  );
  return (harness.database.select(
    harness.database.conversations,
  )..where((row) => row.id.equals(conversation.id))).getSingle();
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test(
    'noAuthenticatedSession rejects before reading or uploading local rows',
    () async {
      final harness = await _createHarness(sessionUserId: null);
      addTearDown(harness.dispose);
      final conversation = await _queueConversation(harness);

      final result = await harness.service.sync();

      expect(result.success, isFalse);
      expect(
        result.error,
        'LOCAL_DATA_OWNERSHIP_REJECTED:noAuthenticatedSession',
      );
      expect(
        await harness.queue.getPendingCount(),
        1,
        reason: 'ownership failure must leave the upload retryable',
      );
      expect(
        await (harness.database.select(
          harness.database.conversations,
        )..where((row) => row.id.equals(conversation.id))).getSingle(),
        isNotNull,
      );
      expect(
        harness.server.rowCount(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
        ),
        0,
      );
      verifyNever(() => harness.auth.bootstrapCiphertextSession());
    },
  );

  for (final disposition in const [
    SyncCiphertextMigrationDisposition.wait,
    SyncCiphertextMigrationDisposition.denied,
  ]) {
    test(
      '${disposition.name} keeps queued data intact and a later sync retries',
      () async {
        final harness = await _createHarness(disposition: disposition);
        addTearDown(harness.dispose);
        await _queueConversation(harness);

        final blocked = await harness.service.sync();

        expect(blocked.success, isFalse);
        expect(blocked.reason, SyncStatusReason.encryptionUpgradeBlocked);
        expect(await harness.queue.getPendingCount(), 1);
        expect(harness.encryption.argon2idWritesEnabled, isFalse);
        expect(
          harness.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
          ),
          0,
        );

        when(
          () => harness.auth.beginArgon2idSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
        final retried = await harness.service.sync();

        expect(retried.success, isTrue, reason: retried.error);
        expect(await harness.queue.getPendingCount(), 0);
        expect(
          harness.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
          ),
          1,
        );
      },
    );
  }
}
