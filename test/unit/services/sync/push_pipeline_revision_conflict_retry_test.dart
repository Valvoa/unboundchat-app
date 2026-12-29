// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart' show SyncResult;
import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';
import '../../../helpers/silent_error_log_capture.dart';

class _DroppedPullAdvanceQueueManager extends SyncQueueManager {
  _DroppedPullAdvanceQueueManager(super.db);
  @override
  Future<bool> advanceEntityBaseRevisionAfterAck({
    required String entityType,
    required int entityId,
    required int? expectedBaseRevision,
    required int acknowledgedRevision,
  }) async {
    return false;
  }
}

void main() {
  const userId = 'revision-conflict-retry-user';
  const syncId = 'revision-conflict-retry-conversation';
  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSyncServerClient serverClient;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late SyncEncryptionService encryption;
  late SyncQueueManager queueManager;
  late SyncStateMachine state;
  late CursorManager cursors;
  late List<int?> submittedBases;
  PushPipeline buildPushPipeline() => PushPipeline(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: queueManager,
    supabase: adapter,
    state: state,
  );
  PullPipeline buildPullPipeline() => PullPipeline(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: queueManager,
    supabase: adapter,
    cursors: cursors,
    state: state,
  );
  Future<void> ageQueueAttempts() {
    return db
        .update(db.syncQueue)
        .write(
          SyncQueueCompanion(
            lastAttempt: Value(
              DateTime.now().subtract(const Duration(hours: 1)),
            ),
          ),
        );
  }

  Future<void> seedPendingDelete() async {
    final base = await buildEncryptedConversationRow(
      encryption,
      ownerUserId: userId,
      syncId: syncId,
      title: 'Server base',
    );
    final seeded = await serverClient.push(
      type: SyncEntityType.conversation,
      batch: [base],
    );
    expect(seeded.rejected, isEmpty);
    final local = await insertTestConversation(
      db,
      syncId: syncId,
      title: 'Locally deleted conversation',
      isDeleted: true,
    );
    await (db.update(
      db.conversations,
    )..where((row) => row.id.equals(local.id))).write(
      const ConversationsCompanion(
        localRevision: Value(2),
        pendingSync: Value(true),
      ),
    );
    await queueManager.enqueueConversation(
      conversationId: local.id,
      syncId: syncId,
      operation: SyncOperation.delete,
    );
  }

  Future<void> pushRemoteEdit(int revision) async {
    final remote = await buildEncryptedConversationRow(
      encryption,
      ownerUserId: userId,
      syncId: syncId,
      title: 'Remote edit at revision $revision',
      revision: revision,
      baseRevision: revision - 1,
    );
    final pushed = await serverClient.push(
      type: SyncEntityType.conversation,
      batch: [remote],
    );
    expect(pushed.rejected, isEmpty);
  }

  Future<SyncResult> pushConflictThenPull() async {
    final firstPush = await buildPushPipeline().drain();
    expect(firstPush.success, isFalse);
    expect(firstPush.error, 'REVISION_CONFLICT');
    expect(firstPush.conflictCount, 1);
    final held = (await db.select(db.syncQueue).get()).single;
    expect(held.retryCount, SyncQueueManager.maxRetries);
    expect(held.errorMessage, startsWith('SYNC_REVISION_CONFLICT_RETRY'));
    final pull = await buildPullPipeline().apply();
    expect(pull.success, isTrue, reason: pull.error);
    return firstPush;
  }

  setUp(() async {
    db = createTestDatabase();
    server = FakeSyncServer.entitled();
    serverClient = server.newClient(userId: userId);
    adapter = FakeSupabaseAdapter(serverClient, userEmail: '$userId@test.com');
    auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    encryption = await initTestEncryption();
    queueManager = _DroppedPullAdvanceQueueManager(db);
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
    cursors = CursorManager(db);
    submittedBases = [];
    adapter.beforeUpsert = (table) async {
      if (table != 'sync_conversations') return;
      final queued = (await db.select(db.syncQueue).get()).single;
      submittedBases.add(queued.baseRevision);
    };
  });
  tearDown(() async {
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });
  test('actual message upload contains no local UI state', () async {
    queueManager = SyncQueueManager(db);
    adapter.beforeUpsert = null;
    final conversation = await insertTestConversation(db, syncId: syncId);
    await serverClient.push(
      type: SyncEntityType.conversation,
      batch: [
        await buildEncryptedConversationRow(
          encryption,
          ownerUserId: userId,
          syncId: syncId,
          title: 'Parent',
        ),
      ],
    );
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'Visible answer',
      syncId: 'ui-state-message',
    );
    await (db.update(db.messages)..where((t) => t.id.equals(message.id))).write(
      const MessagesCompanion(
        uiBlockState: Value('PRIVATE-DRAFT'),
        pendingSync: Value(true),
      ),
    );
    await queueManager.enqueueMessage(
      messageId: message.id,
      syncId: message.syncId,
      operation: SyncOperation.create,
    );
    final result = await buildPushPipeline().drain();
    expect(result.success, isTrue, reason: result.error);
    final remote = (await serverClient.pull(
      type: SyncEntityType.message,
    )).rows.single;
    final payload = await encryption.decryptMessage(
      EncryptedSyncData(
        encryptedContent: remote.encryptedContent,
        nonce: remote.nonce,
      ),
      context: SyncCiphertextContext(
        ownerUserId: userId,
        recordType: 'sync_messages',
        recordId: remote.syncId,
        revision: remote.revision,
      ),
    );
    final envelope =
        (await adapter
                .from('sync_messages')
                .select()
                .eq('sync_id', message.syncId!))
            .single;
    expect(envelope.keys, isNot(contains('ui_block_state')));
    expect(envelope.keys, isNot(contains('uiBlockState')));
    expect(jsonEncode(envelope), isNot(contains('PRIVATE-DRAFT')));
    expect(payload['content'], 'Visible answer');
    expect(jsonEncode(payload), isNot(contains('PRIVATE-DRAFT')));
    expect(payload.keys, isNot(contains('ui_block_state')));
    expect(
      (await (db.select(
        db.messages,
      )..where((t) => t.id.equals(message.id))).getSingle()).uiBlockState,
      'PRIVATE-DRAFT',
    );
  });

  test('revision-conflict hold preserves the claim-token protocol', () async {
    queueManager = SyncQueueManager(db);
    await seedPendingDelete();
    final queued = (await db.select(db.syncQueue).get()).single;
    final claimToken = await queueManager.claimForProcessing(queued);
    expect(claimToken, isNotNull);
    final claimed = (await db.select(db.syncQueue).get()).single;
    expect(claimed.lastAttempt, claimToken);
    expect(
      await queueManager.markRevisionConflictFailed(
        queued.id,
        claimToken: claimToken,
      ),
      isTrue,
    );
    final held = (await db.select(db.syncQueue).get()).single;
    expect(held.retryCount, SyncQueueManager.maxRetries);
    expect(
      await queueManager.advanceEntityBaseRevisionAfterAck(
        entityType: held.entityType,
        entityId: held.entityId,
        expectedBaseRevision: held.baseRevision,
        acknowledgedRevision: 2,
      ),
      isTrue,
    );
    final reconciled = (await db.select(db.syncQueue).get()).single;
    expect(reconciled.baseRevision, 2);
    expect(reconciled.retryCount, 1);
    expect(reconciled.lastAttempt, isNull);
    expect(reconciled.errorMessage, startsWith('SYNC_REVISION_CONFLICT_RETRY'));
  });
  test(
    'a post-pull retry does not present the same stale base twice',
    () async {
      await seedPendingDelete();
      await pushRemoteEdit(2);

      await pushConflictThenPull();
      await ageQueueAttempts();
      await buildPushPipeline().drain();

      expect(
        submittedBases,
        [1, 2],
        reason: 'the pull adopted server revision 2 before the retry',
      );
    },
  );

  test(
    'the retry converges after pull reconciles the local revision',
    () async {
      await seedPendingDelete();
      await pushRemoteEdit(2);
      await pushConflictThenPull();
      await ageQueueAttempts();
      final retry = await buildPushPipeline().drain();
      expect(retry.success, isTrue, reason: retry.error);
      expect(submittedBases, [1, 2]);
      final stored = server.findRow(
        userId: userId,
        type: SyncEntityType.conversation,
        syncId: syncId,
      );
      expect(stored, isNotNull);
      expect(stored!.revision, 3);
      expect(stored.isDeleted, isTrue);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    },
  );
  test(
    'a server that keeps moving exhausts the conflict retry bound',
    () async {
      await seedPendingDelete();
      for (var attempt = 1; attempt <= SyncQueueManager.maxRetries; attempt++) {
        await pushRemoteEdit(attempt + 1);
        final result = await buildPushPipeline().drain();
        expect(result.success, isFalse);
        expect(result.error, 'REVISION_CONFLICT');
        final pull = await buildPullPipeline().apply();
        expect(pull.success, isTrue, reason: pull.error);
        await ageQueueAttempts();
      }
      final afterCooldown = await buildPushPipeline().drain();
      expect(afterCooldown.pushedCount, 0);
      expect(submittedBases, hasLength(SyncQueueManager.maxRetries));
      expect(await queueManager.getFailedOperations(), hasLength(1));
      final retained = (await db.select(db.syncQueue).get()).single;
      expect(retained.retryCount, SyncQueueManager.maxRetries);
      await queueManager.resetFailedOperations();
      final reset = (await db.select(db.syncQueue).get()).single;
      expect(reset.baseRevision, SyncQueueManager.maxRetries + 1);
      expect(reset.retryCount, 0);
      expect(reset.errorMessage, isNull);
      expect(reset.lastAttempt, isNull);
      expect(reset.hasAttemptedWrite, isFalse);
      expect(await queueManager.getPendingOperations(), hasLength(1));
      final retry = await buildPushPipeline().drain();
      expect(retry.success, isTrue, reason: retry.error);
      expect(submittedBases, [1, 2, 3, 4, 5, 6]);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      final stored = server.findRow(
        userId: userId,
        type: SyncEntityType.conversation,
        syncId: syncId,
      );
      expect(stored!.isDeleted, isTrue);
    },
  );
  test(
    'divergent edits preserve a conflict copy instead of overwriting',
    () async {
      queueManager = SyncQueueManager(db);
      const divergentSyncId = 'genuine-divergent-conversation';
      final base = await buildEncryptedConversationRow(
        encryption,
        ownerUserId: userId,
        syncId: divergentSyncId,
        title: 'Shared base',
      );
      expect(
        (await serverClient.push(
          type: SyncEntityType.conversation,
          batch: [base],
        )).rejected,
        isEmpty,
      );
      final local = await insertTestConversation(
        db,
        syncId: divergentSyncId,
        title: 'Local divergent edit',
      );
      await (db.update(
        db.conversations,
      )..where((row) => row.id.equals(local.id))).write(
        const ConversationsCompanion(
          localRevision: Value(2),
          pendingSync: Value(true),
        ),
      );
      await queueManager.enqueueConversation(
        conversationId: local.id,
        syncId: divergentSyncId,
        operation: SyncOperation.update,
      );
      final remote = await buildEncryptedConversationRow(
        encryption,
        ownerUserId: userId,
        syncId: divergentSyncId,
        title: 'Remote divergent edit',
        revision: 2,
        baseRevision: 1,
      );
      expect(
        (await serverClient.push(
          type: SyncEntityType.conversation,
          batch: [remote],
        )).rejected,
        isEmpty,
      );
      final firstPush = await buildPushPipeline().drain();
      expect(firstPush.error, 'REVISION_CONFLICT');
      final pull = await buildPullPipeline().apply();
      expect(pull.success, isTrue, reason: pull.error);
      expect(pull.conflictCount, 1);

      final conversations = await db.select(db.conversations).get();
      final winner = conversations.singleWhere((row) => row.id == local.id);
      final conflict = conversations.singleWhere((row) => row.id != local.id);
      expect(winner.title, 'Remote divergent edit');
      expect(conflict.title, contains('Local divergent edit'));
      final queued = (await db.select(db.syncQueue).get()).single;
      expect(queued.entityId, conflict.id);
      expect(queued.operation, SyncOperation.create);
      expect(queued.baseRevision, isNull);

      final conflictPush = await buildPushPipeline().drain();
      expect(conflictPush.success, isTrue, reason: conflictPush.error);
      final unchangedWinner = server.findRow(
        userId: userId,
        type: SyncEntityType.conversation,
        syncId: divergentSyncId,
      );
      expect(unchangedWinner, isNotNull);
      expect(unchangedWinner!.revision, 2);
      final winnerPayload = await encryption.decryptConversation(
        EncryptedSyncData(
          encryptedContent: unchangedWinner.encryptedContent,
          nonce: unchangedWinner.nonce,
        ),
        context: SyncCiphertextContext(
          ownerUserId: userId,
          recordType: 'sync_conversations',
          recordId: divergentSyncId,
          revision: unchangedWinner.revision,
        ),
      );
      expect(winnerPayload['title'], 'Remote divergent edit');
    },
  );

  for (final error in <String?>[
    for (var tier = 0; tier <= 5; tier++) 'Network: server_busy tier=$tier',
    'Network: server_busy tier=-1',
    'Network: server_busy tier=',
    'Network: server_busy tier=4x',
    'Network: serverXbusy tier=1',
    'real error containing Network: server_busy tier=1',
    '',
    null,
  ]) {
    test('persisted error uploads after capped wait: $error', () async {
      var now = DateTime.now().toUtc();
      queueManager = SyncQueueManager(db, now: () => now, retryJitter: () => 0);
      await seedPendingDelete();
      await db
          .update(db.syncQueue)
          .write(
            SyncQueueCompanion(
              errorMessage: Value(error),
              lastAttempt: Value(now),
            ),
          );
      now = now.add(const Duration(seconds: 81));
      expect((await buildPushPipeline().drain()).success, isTrue);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });
  }

  test('permanent refusal still spends the finite budget', () async {
    var now = DateTime.now().toUtc();
    queueManager = SyncQueueManager(db, now: () => now, retryJitter: () => 0);
    await seedPendingDelete();
    adapter.beforeUpsert = (_) => throw const PostgrestException(
      message: 'permanent refusal',
      code: '23514',
    );
    for (var i = 0; i < SyncQueueManager.maxRetries; i++) {
      await buildPushPipeline().drain();
      now = now.add(const Duration(minutes: 2));
    }
    expect(
      (await queueManager.getFailedOperations()).single.retryCount,
      SyncQueueManager.maxRetries,
    );
    expect(await queueManager.getPendingOperations(), isEmpty);
  });

  test(
    'busy server cannot exhaust a queued write and later upload succeeds',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      var now = DateTime.now().toUtc();
      queueManager = SyncQueueManager(db, now: () => now, retryJitter: () => 0);
      await seedPendingDelete();
      adapter.beforeUpsert = (_) => throw const PostgrestException(
        message: 'sync_owner_busy',
        code: '55P03',
      );
      for (var attempt = 0; attempt < 6; attempt++) {
        await buildPushPipeline().drain();
        final queued = await db.select(db.syncQueue).getSingle();
        expect(queued.retryCount, 0);
        final failures = logs.lines.where(
          (line) => RegExp(
            r'event=\w+\.\w+\.(failed|degraded|blocked)\b',
          ).hasMatch(line),
        );
        expect(failures, hasLength(attempt + 1));
        now = now.add(const Duration(minutes: 2));
      }
      expect(logs.lines.join('\n'), contains('reason=server_busy'));
      expect(
        logs.lines,
        contains(
          allOf(
            contains('step=busy_backoff'),
            contains('retryTier=4'),
            contains('delayMs=80000'),
          ),
        ),
      );
      expect(
        logs.lines,
        contains(
          allOf(
            contains('step=busy_backoff'),
            contains('retryTier=4'),
            contains('delayMs=80000'),
          ),
        ),
      );
      adapter.beforeUpsert = null;
      final result = await buildPushPipeline().drain();
      expect(result.success, isTrue);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    },
  );

  // A permanent revision conflict is raised as PT409 by servers at or after
  // 20260922100000 and as 40001 by anything older. The pipeline must classify
  // both, and must do so from the SQLSTATE alone: these payloads deliberately
  // carry no 'SYNC_REVISION_CONFLICT' marker in the message or details.
  for (final sqlState in const ['PT409', '40001']) {
    test('push classifies a revision conflict raised as $sqlState', () async {
      await seedPendingDelete();
      adapter.beforeUpsert = (table) async {
        if (table != 'sync_conversations') return;
        throw PostgrestException(
          message: 'stale sync revision',
          code: sqlState,
          details: 'table=sync_conversations stored_revision=1',
        );
      };

      final result = await buildPushPipeline().drain();

      expect(result.success, isFalse);
      expect(result.error, 'REVISION_CONFLICT');
      expect(result.conflictCount, 1);
      expect(result.conflictedEntityTypes, {'conversation'});
    });
  }
}
