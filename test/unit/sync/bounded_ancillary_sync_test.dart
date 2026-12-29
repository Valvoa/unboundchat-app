// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/read_status_sync.dart';
import 'package:unboundchat/services/sync/sync_pipeline/realtime_subscription.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/sync_fixtures.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';

const _userId = 'ancillary-user';
const _timeouts = SyncTimeouts(
  read: Duration(milliseconds: 5),
  write: Duration(milliseconds: 5),
);
const _deadline = Duration(seconds: 2);

class _Realtime extends Mock implements RealtimeSubscription {}

class _Queue extends Mock implements SyncQueueManager {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  _cloudAccountTests();
  group('read-status and quiescence', _readStatusTests);
}

void _readStatusTests() {
  late AppDatabase db;
  late SyncEncryptionService encryption;
  late FakeSupabaseAdapter adapter;
  late SyncStateMachine state;
  late _Realtime realtime;
  late _Queue queue;
  late ReadStatusSync service;
  late MockSyncAuthService auth;
  late String currentUserId;
  late Conversation row;
  late List<String> logs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = createTestDatabase();
    adapter = FakeSupabaseAdapter(
      FakeSyncServer.entitled().newClient(userId: _userId),
      userEmail: 'test@example.invalid',
    );
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
    realtime = _Realtime();
    when(() => realtime.incrementVersion()).thenAnswer((_) async {});
    queue = _Queue();
    auth = MockSyncAuthService();
    currentUserId = _userId;
    when(() => auth.userId).thenAnswer((_) => currentUserId);
    encryption = await initTestEncryption();
    service = ReadStatusSync(
      db: db,
      encryption: encryption,
      auth: auth,
      supabase: adapter,
      realtime: realtime,
      queueManager: queue,
      state: state,
      isReady: () => true,
      timeouts: _timeouts,
    );
    row = await insertTestConversation(db, syncId: 'read-marker');
    // A recreated remote row starts at revision 1. Keep the local revision
    // different so an accidental acknowledgement cannot look like no change.
    await (db.update(db.conversations)..where((t) => t.id.equals(row.id)))
        .write(const ConversationsCompanion(localRevision: Value(7)));
    row = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(row.id))).getSingle();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    state.dispose();
    await db.close();
  });

  Future<Conversation> current() => (db.select(
    db.conversations,
  )..where((t) => t.id.equals(row.id))).getSingle();

  void noAck() {
    verifyNever(() => realtime.incrementVersion());
    verifyNever(
      () => queue.advanceEntityBaseRevisionAfterAck(
        entityType: any(named: 'entityType'),
        entityId: any(named: 'entityId'),
        expectedBaseRevision: any(named: 'expectedBaseRevision'),
        acknowledgedRevision: any(named: 'acknowledgedRevision'),
      ),
    );
  }

  test('account switch after remote read aborts before upsert', () async {
    final writes = <String>[];
    adapter.beforeSelect = (table) {
      if (table == 'sync_conversations') currentUserId = 'second-account';
    };
    adapter.beforeUpsert = (table) => writes.add(table);

    await expectLater(
      service.push(row.id, readAt: DateTime.utc(2026)),
      throwsA(
        isA<SyncOwnershipException>().having(
          (error) => error.failure,
          'failure',
          SyncOwnershipFailure.identityMismatch,
        ),
      ),
    );

    expect(writes, isEmpty);
    expect((await current()).localRevision, row.localRevision);
    expect(state.isSyncing, isFalse);
  });

  for (final switchAccount in [false, true]) {
    test(
      'read-status ack ${switchAccount ? "stops after account switch" : "finishes for one account"}',
      () async {
        var reads = 0;
        final writes = <String>[];
        var writesAtSwitch = -1;
        adapter.beforeSelect = (table) {
          if (table != 'sync_conversations') return;
          if (++reads == 2 && switchAccount) {
            writesAtSwitch = writes.length;
            currentUserId = 'second-account';
          }
        };
        adapter.beforeUpsert = writes.add;

        final push = service.push(row.id);
        if (switchAccount) {
          await expectLater(
            push,
            throwsA(
              isA<SyncOwnershipException>().having(
                (error) => error.failure,
                'failure',
                SyncOwnershipFailure.identityMismatch,
              ),
            ),
          );
          expect(writesAtSwitch, 1);
          expect(writes, ['sync_conversations']);
          expect((await current()).localRevision, row.localRevision);
          noAck();
        } else {
          await push;
          expect(reads, 2);
          expect(writes, ['sync_conversations']);
          expect((await current()).localRevision, 1);
          verify(() => realtime.incrementVersion()).called(1);
        }
        expect(state.isSyncing, isFalse);
      },
    );
  }

  test(
    'read timeout releases lock after local marker and unblocks quiescence',
    () async {
      final entered = Completer<void>();
      adapter.beforeSelect = (table) {
        if (table == 'sync_conversations') {
          entered.complete();
          return Completer<void>().future;
        }
      };
      final readAt = DateTime.utc(2026, 9, 19);
      final push = service.push(row.id, readAt: readAt);
      await entered.future.timeout(_deadline);
      expect(state.isSyncing, isTrue);
      final atIdle = state.waitUntilIdle().then((_) => current());
      await push.timeout(_deadline);
      expect(state.isSyncing, isFalse);
      expect((await atIdle.timeout(_deadline)).lastReadAt?.toUtc(), readAt);
      await state.waitUntilIdle().timeout(_deadline);
      adapter.beforeSelect = null;
      await service.push(row.id).timeout(_deadline);
      expect(state.isSyncing, isFalse);
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  test(
    'upsert timeout never acknowledges, retries, or applies late completion',
    () async {
      final release = Completer<void>();
      final committed = Completer<void>();
      var writes = 0;
      adapter.beforeUpsert = (table) {
        writes++;
        return release.future;
      };
      adapter.afterUpsert = (table) {
        committed.complete();
      };
      await service.push(row.id, readAt: DateTime.utc(2026)).timeout(_deadline);
      expect(writes, 1);
      expect((await current()).localRevision, row.localRevision);
      noAck();
      final lines = logs.where(
        (l) => l.contains('event=${LogEvents.syncPushTimedOut.id}'),
      );
      expect(lines, hasLength(1));
      expect(lines.single, isNot(contains('.failed')));
      final before = await current();
      release.complete();
      await committed.future.timeout(_deadline);
      await Future<void>.delayed(Duration.zero);
      expect(await current(), before);
      expect(state.isSyncing, isFalse);
      noAck();
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  test(
    'local database work keeps the lock beyond the network budget',
    () async {
      final transactionEntered = Completer<void>();
      final release = Completer<void>();
      final transaction = db.transaction(() async {
        await db.select(db.conversations).get();
        transactionEntered.complete();
        await release.future;
      });
      await transactionEntered.future.timeout(_deadline);
      final readAt = DateTime.utc(2026, 9, 19);
      adapter.beforeSelect = (table) => Completer<void>().future;
      final push = service.push(row.id, readAt: readAt);
      var idle = false;
      final waiter = state.waitUntilIdle().then((_) {
        idle = true;
      });
      try {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(state.isSyncing, isTrue);
        expect(idle, isFalse);
      } finally {
        release.complete();
      }
      await transaction.timeout(_deadline);
      await push.timeout(_deadline);
      await waiter.timeout(_deadline);
      expect((await current()).lastReadAt?.toUtc(), readAt);
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  test(
    'ack timeout leaves revision unchanged and next push reads before writing',
    () async {
      final release = Completer<void>();
      var reads = 0;
      var writes = 0;
      adapter.beforeSelect = (table) {
        if (table == 'sync_conversations' && ++reads == 2) {
          return release.future;
        }
      };
      adapter.beforeUpsert = (table) {
        writes++;
      };
      await service.push(row.id, readAt: DateTime.utc(2026)).timeout(_deadline);
      expect(reads, 2);
      expect(writes, 1);
      expect((await current()).localRevision, row.localRevision);
      noAck();
      final before = await current();
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(await current(), before);
      noAck();
      final calls = <String>[];
      adapter.beforeSelect = (table) {
        calls.add('read');
      };
      adapter.beforeUpsert = (table) {
        calls.add('write');
      };
      await service
          .push(row.id, readAt: DateTime.utc(2026, 9))
          .timeout(_deadline);
      expect(calls, ['read', 'write', 'read']);
      // The retry settles the marker, but this legacy row has no saved
      // content digest. Only pull can authorize adopting its content base.
      expect((await current()).localRevision, row.localRevision);
      expect(logs.join('\n'), contains('baseAdvanced=false'));
      verify(() => realtime.incrementVersion()).called(1);
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  // A permanent revision conflict is raised as PT409 by servers at or after
  // 20260922100000 and as 40001 by anything older. Both must drive the retry.
  // The message deliberately avoids 'stale sync revision' so only the SQLSTATE
  // branch can classify these.
  for (final sqlState in const ['PT409', '40001']) {
    test(
      'read-status push retries a revision conflict raised as $sqlState',
      () async {
        var writes = 0;
        adapter.beforeUpsert = (table) {
          if (table != 'sync_conversations') return;
          if (++writes == 1) {
            throw PostgrestException(
              message: 'conflicting write',
              code: sqlState,
              details: 'table=sync_conversations stored_revision=1',
            );
          }
        };

        await service
            .push(row.id, readAt: DateTime.utc(2026))
            .timeout(_deadline);

        expect(writes, 2);
        // The remote row did not exist, so the retried write creates it at
        // revision 1 and that is what the local marker acknowledges.
        expect((await current()).localRevision, 1);
        verify(() => realtime.incrementVersion()).called(1);
      },
      timeout: const Timeout(Duration(seconds: 3)),
    );
  }

  test(
    'read-status push does not retry an unrelated SQLSTATE',
    () async {
      var writes = 0;
      adapter.beforeUpsert = (table) {
        if (table != 'sync_conversations') return;
        writes++;
        throw const PostgrestException(
          message: 'permission denied',
          code: '42501',
        );
      };

      await service.push(row.id, readAt: DateTime.utc(2026)).timeout(_deadline);

      expect(writes, 1);
      expect((await current()).localRevision, row.localRevision);
      noAck();
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  SyncService buildSync(MockSyncAuthService auth) {
    when(() => auth.isAuthenticated).thenReturn(true);
    when(() => auth.userId).thenReturn(_userId);
    final consentStorage = MockSecureStorageService();
    when(
      () => consentStorage.read('sync_enabled'),
    ).thenAnswer((_) async => 'true');
    final health = SyncHealthMonitor();
    addTearDown(health.dispose);
    final sync = SyncService(
      db: db,
      consentStorage: consentStorage,
      encryption: encryption,
      auth: auth,
      queueManager: SyncQueueManager(db),
      batteryService: BatteryService(),
      healthMonitor: health,
      sentry: SentryService(analytics: AnalyticsService()),
      supabase: adapter,
      timeouts: _timeouts,
      ownershipGuard: SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated(_userId),
        currentSupabaseUserId: () => _userId,
      ),
    );
    addTearDown(sync.dispose);
    return sync;
  }

  for (final restore in [false, true]) {
    test(
      'read timeout unblocks ${restore ? "restore" : "partition switch"}',
      () async {
        final sync = buildSync(MockSyncAuthService());
        final entered = Completer<void>();
        adapter.beforeSelect = (table) {
          entered.complete();
          return Completer<void>().future;
        };
        final push = sync.syncLastReadAt(row.id, readAt: DateTime.utc(2026));
        await entered.future.timeout(_deadline);
        final quiescence = restore
            ? sync.beginDatabaseRestore()
            : sync.beginLocalDataPartitionSwitch();
        await push.timeout(_deadline);
        await quiescence.timeout(_deadline);
        expect(sync.isSyncing, isFalse);
        expect((await current()).lastReadAt?.toUtc(), DateTime.utc(2026));
      },
      timeout: const Timeout(Duration(seconds: 3)),
    );
  }
}

class _StalledCloudProfile {
  final adapter = FakeSupabaseAdapter(
    FakeSyncServer.entitled().newClient(userId: _userId),
    userEmail: 'test@example.invalid',
  );
  final guard = SyncIdentityGuard(
    identity: LocalDataIdentity.authenticated(_userId),
    currentSupabaseUserId: () => _userId,
  );
  final entered = Completer<void>();
  final release = Completer<void>();
  late final SyncAuthService auth;

  _StalledCloudProfile() {
    final storage = MockSecureStorageService();
    when(() => storage.read(any())).thenAnswer((_) async => null);
    auth = SyncAuthService(
      supabaseClient: adapter,
      secureStorage: storage,
      timeouts: _timeouts,
      ownershipGuard: guard,
    );
    adapter.beforeSelect = (table) async {
      if (table != 'user_sync_profiles') return;
      if (!entered.isCompleted) entered.complete();
      await release.future;
    };
    addTearDown(adapter.auth.dispose);
    addTearDown(auth.dispose);
  }

  Future<void> drain(WidgetTester tester) async {
    // StreamSubscription.cancel can complete through a cached SDK future
    // outside the fake zone. Drain that continuation at the same fake time.
    await tester.runAsync(() async {});
    await tester.pump();
  }
}

void _cloudAccountTests() {
  testWidgets(
    'cloud account timeout returns accountValidityCheckFailed and unlocks pushOnly',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final db = createTestDatabase();
      addTearDown(db.close);
      final profile = _StalledCloudProfile();
      final encryption = MockSyncEncryptionService();
      when(() => encryption.isInitialized).thenReturn(true);
      final queue = _Queue();
      when(() => queue.getPendingCount()).thenAnswer((_) async => 1);
      final consentStorage = MockSecureStorageService();
      when(
        () => consentStorage.read('sync_enabled'),
      ).thenAnswer((_) async => 'true');
      final health = SyncHealthMonitor();
      addTearDown(health.dispose);
      final sync = SyncService(
        db: db,
        consentStorage: consentStorage,
        encryption: encryption,
        auth: profile.auth,
        queueManager: queue,
        batteryService: BatteryService(),
        healthMonitor: health,
        sentry: SentryService(analytics: AnalyticsService()),
        supabase: profile.adapter,
        timeouts: _timeouts,
        ownershipGuard: profile.guard,
      );
      addTearDown(sync.dispose);

      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        SyncResult? result;
        unawaited(
          sync.pushOnly().then<void>((value) {
            result = value;
          }),
        );

        await tester.pump();
        expect(profile.entered.isCompleted, isTrue);
        expect(sync.isSyncing, isTrue);

        await tester.pump(const Duration(milliseconds: 4));
        expect(result, isNull);
        expect(sync.isSyncing, isTrue);

        await tester.pump(const Duration(milliseconds: 1));
        await profile.drain(tester);
        expect(result, isNotNull);
        expect(result!.reason, SyncStatusReason.accountValidityCheckFailed);
        expect(sync.isSyncing, isFalse);
        expect(
          logs,
          contains(
            matches(
              r'\bevent=sync\.pull\.timed_out\s.*'
              r'\boperation=cloud_account_state(?:\s|$)',
            ),
          ),
        );
      } finally {
        profile.release.complete();
        try {
          await tester.pump();
          await profile.drain(tester);
        } finally {
          AppLogger.instance.clearSessionSink();
        }
      }
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  testWidgets(
    'cloud account profile read has a typed unknown deadline',
    (tester) async {
      final profile = _StalledCloudProfile();
      Object? failure;
      unawaited(
        profile.auth.getCloudAccountState().then<void>(
          (_) {},
          onError: (Object error) {
            failure = error;
          },
        ),
      );
      try {
        await tester.pump();
        expect(profile.entered.isCompleted, isTrue);

        await tester.pump(_timeouts.read);
        await profile.drain(tester);
        expect(failure, isA<BoundedRemoteTimeout>());
      } finally {
        profile.release.complete();
        await tester.pump();
        await profile.drain(tester);
      }
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );
}
