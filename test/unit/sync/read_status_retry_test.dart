// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/read_status_sync.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/realtime_subscription.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/sync_fixtures.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';

const _userId = 'retry-user';

class _Realtime extends Mock implements RealtimeSubscription {}

class _Queue extends Mock implements SyncQueueManager {}

/// A read marker whose merge failed is kept for the next successful sync
/// cycle. These pin who may retry it, and when.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSupabaseAdapter adapter;
  late SyncEncryptionService encryption;
  late SyncStateMachine state;
  late MockSyncAuthService auth;
  late String currentUserId;
  late bool offline;
  late List<String> calls;
  late Conversation row;

  ReadStatusSync merger() {
    final realtime = _Realtime();
    when(() => realtime.incrementVersion()).thenAnswer((_) async {});
    return ReadStatusSync(
      db: db,
      encryption: encryption,
      auth: auth,
      supabase: adapter,
      realtime: realtime,
      queueManager: _Queue(),
      state: state,
      isReady: () => true,
    );
  }

  setUp(() async {
    db = createTestDatabase();
    server = FakeSyncServer.entitled();
    adapter = FakeSupabaseAdapter(
      server.newClient(userId: _userId),
      userEmail: 'retry@example.invalid',
    );
    encryption = await initTestEncryption();
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
    auth = MockSyncAuthService();
    currentUserId = _userId;
    when(() => auth.userId).thenAnswer((_) => currentUserId);
    offline = false;
    calls = [];
    adapter
      ..beforeSelect = (table) {
        calls.add('select $table');
        if (offline) throw const SocketException('synthetic offline');
      }
      ..beforeUpsert = (table) {
        calls.add('upsert $table');
        if (offline) throw const SocketException('synthetic offline');
      };
    row = await insertTestConversation(db, syncId: 'retry-marker');
  });

  tearDown(() async {
    state.dispose();
    await db.close();
  });

  Future<DateTime?> serverReadAt() async {
    final stored = server.findRow(
      userId: _userId,
      type: SyncEntityType.conversation,
      syncId: 'retry-marker',
    );
    if (stored == null) return null;
    final payload = await encryption.decryptConversation(
      EncryptedSyncData(
        encryptedContent: stored.encryptedContent,
        nonce: stored.nonce,
      ),
    );
    final raw = payload['last_read_at'] as String?;
    return raw == null ? null : DateTime.parse(raw).toLocal();
  }

  /// The open chat marks read while the device is offline.
  Future<DateTime> failedMark(ReadStatusSync sync) async {
    final readAt = DateTime(2026, 10, 12, 13, 43, 5);
    offline = true;
    await sync.push(row.id, readAt: readAt);
    offline = false;
    expect(await serverReadAt(), isNull);
    calls.clear();
    return readAt;
  }

  test('a retry merges the marker the failed merge left behind', () async {
    final sync = merger();
    final readAt = await failedMark(sync);

    await sync.retryPending();

    expect(await serverReadAt(), readAt);
    calls.clear();
    await sync.retryPending();
    expect(calls, isEmpty, reason: 'a merged marker is not retried again');
  });

  test(
    'force-resync cursor reset keeps the retry for a later upload',
    () async {
      final sync = merger();
      final readAt = await failedMark(sync);
      final cursors = CursorManager(db);
      await cursors.setChangeSeqCursor('conversation', BigInt.from(23));

      // forceResync uses this exact reset before its next sync cycle.
      await cursors.clearAll();

      expect((await cursors.getCursor('conversation')).isNone, isTrue);
      final pending =
          await (db.select(db.syncState)
                ..where((t) => t.entityType.equals('read_status_retry')))
              .getSingleOrNull();
      expect(
        pending,
        isNotNull,
        reason: 'resync must keep pending read intent',
      );
      await merger().retryPending();
      expect(await serverReadAt(), readAt);
      expect(await db.select(db.syncState).get(), isEmpty);
    },
  );

  test('the retry outlives the process that recorded it', () async {
    final readAt = await failedMark(merger());

    await merger().retryPending();

    expect(await serverReadAt(), readAt);
  });

  test('a newer marker merged into the stored chat is a UTC instant', () async {
    final sync = merger();
    final first = DateTime.fromMillisecondsSinceEpoch(1000);
    final second = DateTime.fromMillisecondsSinceEpoch(2000);
    await sync.push(row.id, readAt: first);
    expect(await serverReadAt(), first);

    await sync.push(row.id, readAt: second);

    final stored = server.findRow(
      userId: _userId,
      type: SyncEntityType.conversation,
      syncId: 'retry-marker',
    )!;
    final payload = await encryption.decryptConversation(
      EncryptedSyncData(
        encryptedContent: stored.encryptedContent,
        nonce: stored.nonce,
      ),
    );
    final raw = payload['last_read_at'] as String;
    expect(raw, endsWith('Z'));
    expect(DateTime.parse(raw).millisecondsSinceEpoch, 2000);
  });

  test('another signed-in account never receives the marker', () async {
    final sync = merger();
    final readAt = await failedMark(sync);

    currentUserId = 'other-account';
    await sync.retryPending();
    expect(calls, isEmpty);
    expect(await serverReadAt(), isNull);

    currentUserId = _userId;
    await sync.retryPending();
    expect(await serverReadAt(), readAt);
  });

  test('a wipe in progress stops the retry', () async {
    final sync = merger();
    await failedMark(sync);

    state.setWiping(true);
    await sync.retryPending();

    expect(calls, isEmpty);
    expect(await serverReadAt(), isNull);
  });

  test('a retry that fails again ends its pass', () async {
    final sync = merger();
    final second = await insertTestConversation(db, syncId: 'retry-second');
    await failedMark(sync);
    offline = true;
    await sync.push(second.id, readAt: DateTime(2026, 10, 12, 13, 44));
    calls.clear();

    await sync.retryPending();

    expect(calls, ['select sync_conversations'], reason: 'one attempt only');
    offline = false;
    await sync.retryPending();
    expect(await serverReadAt(), isNotNull);
    expect(
      server.findRow(
        userId: _userId,
        type: SyncEntityType.conversation,
        syncId: 'retry-second',
      ),
      isNotNull,
    );
  });

  test('a conversation deleted meanwhile is dropped', () async {
    final sync = merger();
    await failedMark(sync);
    await (db.update(db.conversations)..where((t) => t.id.equals(row.id)))
        .write(const ConversationsCompanion(isDeleted: Value(true)));

    await sync.retryPending();
    calls.clear();
    await sync.retryPending();

    expect(calls, isEmpty);
    expect(await serverReadAt(), isNull);
  });
}
