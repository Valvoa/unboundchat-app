// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show AgentRunStatus, AttachmentType, SyncOperation;
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/auth/ciphertext_migration_gate.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/read_status_sync.dart';
import 'package:unboundchat/services/sync/sync_pipeline/realtime_subscription.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_types.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

class _Realtime extends Mock implements RealtimeSubscription {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const userId = 'chunk5-user';
  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSyncServerClient client;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late SyncEncryptionService encryption;
  late SyncQueueManager queue;
  late SyncStateMachine state;
  late List<String> logs;

  PushPipeline push() => PushPipeline(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: queue,
    supabase: adapter,
    state: state,
  );
  PullPipeline pull() => PullPipeline(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: queue,
    supabase: adapter,
    state: state,
    cursors: CursorManager(db),
  );
  RealtimeSubscription realtime() => RealtimeSubscription(
    supabase: adapter,
    auth: auth,
    encryption: encryption,
    queueManager: queue,
    healthMonitor: SyncHealthMonitor(),
    state: state,
    onVersionIncrease: () async {},
    timeouts: const SyncTimeouts(
      read: Duration(milliseconds: 30),
      write: Duration(milliseconds: 30),
    ),
  );
  Future<void> seed(
    String id, {
    String title = 'Base',
    int revision = 1,
  }) async {
    final result = await client.push(
      type: SyncEntityType.conversation,
      batch: [
        await buildEncryptedConversationRow(
          encryption,
          ownerUserId: userId,
          syncId: id,
          title: title,
          revision: revision,
          baseRevision: revision == 1 ? null : revision - 1,
        ),
      ],
    );
    expect(result.rejected, isEmpty);
  }

  setUp(() async {
    db = createTestDatabase();
    server = FakeSyncServer.entitled();
    client = server.newClient(userId: userId);
    adapter = FakeSupabaseAdapter(client, userEmail: 'chunk5@test.invalid');
    auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    when(() => auth.ensureValidToken()).thenAnswer((_) async => true);
    when(
      () => auth.getCloudAccountState(),
    ).thenAnswer((_) async => SyncCloudAccountState.current);
    encryption = await initTestEncryption();
    queue = SyncQueueManager(db);
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });

  for (final concurrent in [false, true]) {
    test(
      '9jai6 read ack retains unseen content base, concurrent=$concurrent',
      () async {
        await seed('read');
        expect((await pull().apply()).success, isTrue);
        final row = await db.select(db.conversations).getSingle();
        await seed('read', title: 'Remote title', revision: 2);
        Future<void> localEdit() async {
          final current = await db.select(db.conversations).getSingle();
          await db
              .update(db.conversations)
              .write(
                ConversationsCompanion(
                  modelId: const Value('new-model'),
                  pendingSync: const Value(true),
                  localRevision: Value(current.localRevision + 1),
                ),
              );
          await queue.enqueueConversation(
            conversationId: row.id,
            syncId: 'read',
            operation: SyncOperation.update,
          );
        }

        if (concurrent) {
          adapter.beforeUpsert = (table) async {
            if (table == 'sync_conversations') await localEdit();
          };
        }
        final notifications = _Realtime();
        when(() => notifications.incrementVersion()).thenAnswer((_) async {});
        await ReadStatusSync(
          db: db,
          encryption: encryption,
          auth: auth,
          supabase: adapter,
          realtime: notifications,
          queueManager: queue,
          state: state,
          isReady: () => true,
        ).push(row.id, readAt: DateTime.utc(2026, 11, 6));
        adapter.beforeUpsert = null;
        if (!concurrent) await localEdit();
        final queued = await db.select(db.syncQueue).getSingle();
        expect(
          queued.baseRevision,
          row.localRevision,
          reason: 'unseen remote content must not authorize a local overwrite',
        );
        expect((await push().drain()).error, 'REVISION_CONFLICT');
        final remote = server.findRow(
          userId: userId,
          type: SyncEntityType.conversation,
          syncId: 'read',
        )!;
        final payload = await encryption.decryptConversation(
          EncryptedSyncData(
            encryptedContent: remote.encryptedContent,
            nonce: remote.nonce,
          ),
        );
        expect(payload['title'], 'Remote title');
        expect(
          DateTime.parse(payload['last_read_at'] as String).toUtc(),
          DateTime.utc(2026, 11, 6),
        );
      },
    );
  }

  test('0kwuk superseded upload commits its queued base and receipt', () async {
    await seed('superseded');
    expect((await pull().apply()).success, isTrue);
    final row = await db.select(db.conversations).getSingle();
    await db
        .update(db.conversations)
        .write(
          ConversationsCompanion(
            title: const Value('First edit'),
            pendingSync: const Value(true),
            localRevision: Value(row.localRevision + 1),
          ),
        );
    await queue.enqueueConversation(
      conversationId: row.id,
      syncId: 'superseded',
      operation: SyncOperation.update,
    );
    var changed = false;
    adapter.beforeUpsert = (table) async {
      if (table != 'sync_conversations' || changed) return;
      changed = true;
      await db
          .update(db.conversations)
          .write(
            ConversationsCompanion(
              title: const Value('Second edit'),
              localRevision: Value(row.localRevision + 2),
            ),
          );
      await queue.enqueueConversation(
        conversationId: row.id,
        syncId: 'superseded',
        operation: SyncOperation.update,
      );
    };
    expect((await push().drain()).conflictCount, 0);
    final queued = await db.select(db.syncQueue).getSingle();
    expect(queued.baseRevision, 2);
    final receipt =
        await (db.select(db.syncState)..where(
              (t) => t.entityType.equals('conversation_base:superseded'),
            ))
            .getSingle();
    expect(receipt.lastSyncCursor, startsWith('1:2:'));
    expect(
      (await db.select(db.conversations).getSingle()).title,
      'Second edit',
    );
    expect((await push().drain()).conflictCount, 0);
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });

  test('zyd4y full held batch cannot starve independent ready work', () async {
    for (var i = 0; i < 50; i++) {
      await queue.enqueue(
        entityType: 'conversation',
        entityId: i + 100,
        syncId: 'held-$i',
        operation: SyncOperation.create,
      );
    }
    await db
        .update(db.syncQueue)
        .write(const SyncQueueCompanion(hasAttemptedWrite: Value(true)));
    await queue.enqueue(
      entityType: 'attachment',
      entityId: 1,
      operation: SyncOperation.create,
    );
    final result = await push().drain(heldEntityTypes: {'conversation'});
    expect(result.pushedCount, 1);
    final retained = await db.select(db.syncQueue).get();
    expect(retained, hasLength(50));
    expect(
      retained.every((op) => op.hasAttemptedWrite && op.lastAttempt == null),
      isTrue,
    );
    expect(adapter.requestedTables, isNot(contains('sync_conversations')));
    expect(logs.join('\n'), contains('reason=ack_undetermined'));
  });

  test(
    'z4e2b orphan repair cascades children, detaches runs and retires queue',
    () async {
      final chat = await insertTestConversation(db, isDeleted: true);
      final message = await insertTestMessage(
        db,
        conversationId: chat.id,
        syncId: 'orphan',
      );
      await db
          .into(db.citations)
          .insert(
            CitationsCompanion.insert(
              messageId: message.id,
              url: 'https://fixture.invalid/cite',
            ),
          );
      await db
          .into(db.searchImages)
          .insert(
            SearchImagesCompanion.insert(
              messageId: message.id,
              url: 'https://fixture.invalid/image',
            ),
          );
      final attachment = await db
          .into(db.attachments)
          .insert(
            AttachmentsCompanion.insert(
              messageId: message.id,
              filePath: 'remote-placeholder',
              fileName: 'file',
              type: AttachmentType.document,
              fileSize: 1,
            ),
          );
      await db
          .into(db.agentRuns)
          .insert(
            AgentRunsCompanion.insert(
              title: 'Retained',
              query: 'Fixture',
              status: AgentRunStatus.completed,
              conversationId: Value(chat.id),
              assistantMessageId: Value(message.id),
            ),
          );
      await queue.enqueueMessage(
        messageId: message.id,
        syncId: 'orphan',
        operation: SyncOperation.update,
      );
      await queue.enqueue(
        entityType: 'attachment',
        entityId: attachment,
        operation: SyncOperation.create,
      );
      await queue.enqueue(
        entityType: 'attachment',
        entityId: attachment + 100,
        operation: SyncOperation.create,
      );
      await pull().cleanupOrphans();
      expect(await db.select(db.messages).get(), isEmpty);
      expect(await db.select(db.citations).get(), isEmpty);
      expect(await db.select(db.searchImages).get(), isEmpty);
      expect(await db.select(db.attachments).get(), isEmpty);
      final run = await db.select(db.agentRuns).getSingle();
      expect(run.assistantMessageId, isNull);
      expect(run.conversationId, chat.id);
      expect(
        (await db.select(db.syncQueue).getSingle()).entityId,
        attachment + 100,
      );
      expect(logs.join('\n'), contains('phase=cleaned'));
      expect(
        logs.join('\n'),
        isNot(contains('event=sync.local_orphan_cleanup.failed')),
      );
    },
  );

  test(
    'subscribe setup retains server refusal without private content',
    () async {
      when(() => auth.getCloudAccountState()).thenThrow(
        const PostgrestException(
          message: 'PRIVATE_SERVER_MESSAGE',
          code: '42501',
        ),
      );
      final subscription = realtime();
      addTearDown(subscription.unsubscribe);
      expect(await subscription.subscribe(), isFalse);
      final terminal = logs
          .where(
            (line) => line.contains('event=sync.realtime_subscribe.failed'),
          )
          .single;
      expect(terminal, contains('stage=account_state'));
      expect(terminal, contains('operationId='));
      expect(terminal, contains('providerCode=42501'));
      expect(terminal, contains('errorCode=sync_cloud_permission_denied'));
      expect(logs.join(), isNot(contains('PRIVATE_SERVER_MESSAGE')));
    },
  );

  test('subscribe inside the bootstrap retry window logs blocked', () async {
    when(() => auth.getCloudAccountState()).thenThrow(
      const SyncReasonException(
        SyncStatusReason.accountValidityCheckFailed,
        cause: CiphertextMigrationGate.bootstrapRetryBackoff,
      ),
    );
    final subscription = realtime();
    addTearDown(subscription.unsubscribe);
    expect(await subscription.subscribe(), isFalse);
    expect(
      logs.join('\n'),
      isNot(contains('event=sync.realtime_subscribe.failed')),
    );
    final blocked = logs
        .where((line) => line.contains('event=sync.realtime_subscribe.blocked'))
        .single;
    expect(blocked, contains('stage=account_state'));
    expect(blocked, contains('reason=bootstrap_retry_backoff'));
    expect(blocked, contains('errorCode=sync_cloud_bootstrap_refused'));
  });

  test(
    'other blocked account-check causes still log subscribe failed',
    () async {
      when(() => auth.getCloudAccountState()).thenThrow(
        const SyncOwnershipException(SyncOwnershipFailure.partitionNotReady),
      );
      final subscription = realtime();
      addTearDown(subscription.unsubscribe);
      expect(await subscription.subscribe(), isFalse);
      expect(
        logs.join('\n'),
        isNot(contains('event=sync.realtime_subscribe.blocked')),
      );
      final failed = logs
          .where(
            (line) => line.contains('event=sync.realtime_subscribe.failed'),
          )
          .single;
      expect(failed, contains('reason=partition_not_ready'));
    },
  );

  test('bkn8v stalled initial profile read has a finite deadline', () async {
    await client.writeProfile({'id': userId});
    adapter.beforeSelect = (table) =>
        table == 'user_sync_profiles' ? Completer<void>().future : null;
    final subscription = realtime();
    addTearDown(subscription.unsubscribe);
    expect(
      await subscription.subscribe().timeout(const Duration(seconds: 1)),
      isFalse,
    );
    expect(logs.join('\n'), contains('event=sync.pull.timed_out'));
    expect(logs.join('\n'), contains('operation=initial_profile'));
  });

  test('5u6us unsubscribe fences an admitted account check', () async {
    await client.writeProfile({'id': userId});
    final accountCheck = Completer<SyncCloudAccountState>();
    when(
      () => auth.getCloudAccountState(),
    ).thenAnswer((_) => accountCheck.future);
    final subscription = realtime();
    addTearDown(subscription.unsubscribe);
    final active = subscription.subscribe();
    await subscription.unsubscribe();
    accountCheck.complete(SyncCloudAccountState.current);
    expect(await active, isFalse);
    expect(adapter.requestedTables, isEmpty);
  });

  test(
    '5u6us stale failed subscribe cannot restart its reconnect timer',
    () async {
      await client.writeProfile({'id': userId});
      final selected = Completer<void>();
      final release = Completer<void>();
      adapter.beforeSelect = (table) async {
        if (table != 'user_sync_profiles') return;
        if (!selected.isCompleted) selected.complete();
        await release.future;
        throw StateError('fixture stale profile read');
      };
      final subscription = realtime();
      addTearDown(subscription.unsubscribe);
      final active = subscription.subscribe();
      await selected.future;
      await subscription.unsubscribe();
      release.complete();
      expect(await active, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 5100));
      expect(
        logs.join('\n'),
        isNot(contains('event=sync.realtime_reconnect.observed')),
      );
      final terminal = logs
          .where(
            (line) => line.contains('event=sync.realtime_subscribe.failed'),
          )
          .single;
      expect(terminal, contains('stage=initial_profile'));
      expect(terminal, contains('operationId='));
      expect(terminal, contains('errorType=StateError'));
    },
  );

  test(
    'bkn8v stalled manual version fallback remains unknown and bounded',
    () async {
      await client.writeProfile({'id': userId});
      adapter.beforeRpc = (_) => throw StateError('fixture RPC unavailable');
      final lateWrite = Completer<void>();
      adapter.beforeUpdate = (_) => lateWrite.future;
      final subscription = realtime();
      await subscription.incrementVersion().timeout(const Duration(seconds: 1));
      expect(logs.join('\n'), contains('event=sync.version.timed_out'));
      expect(logs.join('\n'), isNot(contains('event=sync.version.failed')));
      lateWrite.complete();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(logs.join('\n'), isNot(contains('phase=manual')));
    },
  );
}
