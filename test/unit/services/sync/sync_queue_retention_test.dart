// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_pipeline/post_sync_hooks.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_service.dart'
    show SyncStatusReason;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

class _MockSupabaseClient extends Mock implements SupabaseClient {}

Future<void> finalizeQueue(AppDatabase db, SyncQueueManager manager) async {
  final auth = MockSyncAuthService();
  when(() => auth.userId).thenReturn(null);
  final state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
  final health = SyncHealthMonitor();
  addTearDown(state.dispose);
  addTearDown(health.dispose);
  final hooks = PostSyncHooks(
    db: db,
    supabase: _MockSupabaseClient(),
    state: state,
    queueManager: manager,
    auth: auth,
    healthMonitor: health,
  );
  var callbackRan = false;
  hooks.setOnSyncComplete(() async {
    callbackRan = true;
  });
  final result = await hooks.finalize(
    const SyncRunSummary(
      totalPushed: 0,
      totalPulled: 0,
      totalConflicts: 0,
      writeBlockReason: null,
      pushDurationMs: 0,
      pullDurationMs: 0,
      attachmentDurationMs: 0,
      totalDurationMs: 0,
      writesAllowed: false,
    ),
  );
  expect(result.reason, SyncStatusReason.pendingRetry);
  expect(callbackRan, isTrue);
}

void main() {
  for (final change in ['conflict', 'new failure', 'retry already reset']) {
    test(
      'automatic recovery preserves concurrent $change at write boundary',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final manager = SyncQueueManager(db);
        final oldAttempt = DateTime.now().subtract(const Duration(days: 60));
        final queued = await insertTestSyncQueueItem(
          db,
          entityType: 'conversation',
          entityId: 1,
          retryCount: SyncQueueManager.maxRetries,
          lastAttempt: oldAttempt,
        );
        final error = change == 'conflict'
            ? 'SYNC_REVISION_CONFLICT_RETRY attempt=5 local_base=2'
            : 'newer failure';
        final retryCount = change == 'retry already reset'
            ? 1
            : SyncQueueManager.maxRetries;
        final lastAttempt = change == 'new failure'
            ? DateTime.now()
            : oldAttempt;
        final interceptor = _BeforeRecoveryWrite(
          queueId: queued.id,
          error: error,
          retryCount: retryCount,
          lastAttempt: lastAttempt,
        );
        final recovered = await db.runWithInterceptor(
          manager.autoRecoverStuckItems,
          interceptor: interceptor,
        );
        expect(interceptor.injected, isTrue);
        expect(recovered, 0);
        final retained = await (db.select(
          db.syncQueue,
        )..where((row) => row.id.equals(queued.id))).getSingle();
        expect(retained.errorMessage, error);
        expect(retained.retryCount, retryCount);
        expect(
          retained.lastAttempt!.millisecondsSinceEpoch ~/ 1000,
          lastAttempt.millisecondsSinceEpoch ~/ 1000,
        );
      },
    );
  }
  for (final failCleanup in [false, true]) {
    test(
      failCleanup
          ? 'cleanup SQL failure does not abort finalize'
          : 'cleanup and audit retain a soft-deleted conversation tombstone',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final manager = SyncQueueManager(db);
        final local = await insertTestConversation(db, isDeleted: !failCleanup);
        await (db.update(db.conversations)..where((t) => t.id.equals(local.id)))
            .write(const ConversationsCompanion(pendingSync: Value(true)));
        final queued = await insertTestSyncQueueItem(
          db,
          entityType: 'conversation',
          entityId: local.id,
          operation: failCleanup ? SyncOperation.update : SyncOperation.delete,
          retryCount: SyncQueueManager.maxRetries,
          lastAttempt: DateTime.now().subtract(const Duration(days: 60)),
        );
        if (failCleanup) {
          await db.customStatement(
            "CREATE TRIGGER fail_cleanup BEFORE DELETE ON sync_queue "
            "BEGIN SELECT RAISE(ABORT, 'injected cleanup failure'); END",
          );
        }
        await finalizeQueue(db, manager);
        expect(await manager.getFailedOperations(), [queued]);
      },
    );
  }

  test('cleanup retains non-audited intents across database reopen', () async {
    final directory = await Directory.current.createTemp('retention-test-');
    final file = File('${directory.path}/queue.sqlite');
    var db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(() async {
      await db.close();
      await directory.delete(recursive: true);
    });
    final expected = <SyncQueueData>[];
    var entityId = 0;
    for (final type in ['folder', 'tool_data', 'agent_memory']) {
      for (final operation in SyncOperation.values) {
        for (final conflict in [false, true]) {
          for (final attempted in [false, true]) {
            final payload = buildEncryptedRow();
            expected.add(
              await insertTestSyncQueueItem(
                db,
                entityType: type,
                entityId: ++entityId,
                syncId: payload.syncId,
                operation: operation,
                baseRevision: operation == SyncOperation.create ? null : 1,
                retryCount: SyncQueueManager.maxRetries,
                errorMessage: conflict
                    ? 'SYNC_REVISION_CONFLICT_RETRY attempt=5 local_base=1'
                    : 'network unavailable',
                lastAttempt: attempted
                    ? DateTime.now().subtract(const Duration(days: 60))
                    : null,
                hasAttemptedWrite: attempted,
              ),
            );
          }
        }
      }
    }
    final manager = SyncQueueManager(db);
    expect(await manager.cleanup(), 0);
    expect(await manager.cleanup(olderThan: Duration.zero), 0);
    expect(await manager.cleanup(olderThan: const Duration(days: 1)), 0);
    expect(await manager.getFailedOperations(), unorderedEquals(expected));
    await db.close();
    db = AppDatabase.forTesting(NativeDatabase(file));
    final reopened = SyncQueueManager(db);
    expect(await reopened.getFailedOperations(), unorderedEquals(expected));
    expect(await reopened.getPendingOperations(), isEmpty);
  });

  test(
    'cleanup releases audited ordinary failures for the healing audit',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final manager = SyncQueueManager(db);
      final local = await insertTestConversation(db);
      await (db.update(db.conversations)..where((t) => t.id.equals(local.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await insertTestSyncQueueItem(
        db,
        entityType: 'conversation',
        entityId: local.id,
        retryCount: SyncQueueManager.maxRetries,
        lastAttempt: DateTime.now().subtract(const Duration(days: 60)),
      );
      expect(await manager.cleanup(), 1);
      expect(await manager.getFailedOperations(), isEmpty);
    },
  );

  for (final operation in SyncOperation.values) {
    for (final baseCase in [
      'unchanged',
      'missing',
      'queued ahead',
      'rejection ahead',
    ]) {
      test('explicit retry holds $operation with $baseCase base', () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final manager = SyncQueueManager(db);
        final local = await insertTestConversation(db);
        await (db.update(db.conversations)
              ..where((row) => row.id.equals(local.id)))
            .write(const ConversationsCompanion(localRevision: Value(3)));
        final held = await insertTestSyncQueueItem(
          db,
          entityType: 'conversation',
          entityId: baseCase == 'missing' ? local.id + 1 : local.id,
          operation: operation,
          baseRevision: baseCase == 'queued ahead' ? 3 : 1,
          retryCount: SyncQueueManager.maxRetries,
          errorMessage:
              'SYNC_REVISION_CONFLICT_RETRY attempt=5 local_base='
              '${baseCase == 'queued ahead'
                  ? 1
                  : baseCase == 'rejection ahead'
                  ? 3
                  : 2}',
          lastAttempt: DateTime.now().subtract(const Duration(days: 60)),
          hasAttemptedWrite: true,
        );
        // Reset first so this regression detects stale replay separately
        // from the retention failure.
        for (var attempt = 0; attempt < 2; attempt++) {
          await manager.resetFailedOperations();
          expect(await manager.getFailedOperations(), [held]);
          expect(await manager.getPendingOperations(), isEmpty);
          expect(await manager.cleanup(), 0);
        }
      });
    }
  }

  test('explicit retry rebases only beyond both recorded bases', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final manager = SyncQueueManager(db);
    final local = await insertTestConversation(db);
    await (db.update(db.conversations)..where((row) => row.id.equals(local.id)))
        .write(const ConversationsCompanion(localRevision: Value(5)));
    await insertTestSyncQueueItem(
      db,
      entityType: 'conversation',
      entityId: local.id,
      operation: SyncOperation.update,
      baseRevision: 2,
      retryCount: SyncQueueManager.maxRetries,
      errorMessage: 'SYNC_REVISION_CONFLICT_RETRY attempt=5 local_base=3',
      hasAttemptedWrite: true,
    );
    await manager.resetFailedOperations();
    final pending = (await manager.getPendingOperations()).single;
    expect(pending.baseRevision, 4);
    expect(pending.retryCount, 0);
    expect(pending.errorMessage, isNull);
    expect(pending.hasAttemptedWrite, isFalse);
    final claim = await manager.claimForProcessing(pending);
    expect(claim, isNotNull);
    await manager.markRevisionConflictFailed(pending.id, claimToken: claim);
    final rejected = (await manager.getFailedOperations()).single;
    await manager.resetFailedOperations();
    await manager.resetFailedOperations();
    expect(await manager.getFailedOperations(), [rejected]);
    expect(await manager.getPendingOperations(), isEmpty);
  });
}

/// Models a newer committed writer immediately before recovery's SQL executes.
class _BeforeRecoveryWrite extends QueryInterceptor {
  _BeforeRecoveryWrite({
    required this.queueId,
    required this.error,
    required this.retryCount,
    required this.lastAttempt,
  });

  final int queueId;
  final String error;
  final int retryCount;
  final DateTime lastAttempt;
  bool injected = false;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (!injected && statement.startsWith('UPDATE "sync_queue"')) {
      injected = true;
      await executor.runUpdate(
        'UPDATE sync_queue SET retry_count = ?, error_message = ?, '
        'last_attempt = ? WHERE id = ?',
        [
          retryCount,
          error,
          lastAttempt.millisecondsSinceEpoch ~/ 1000,
          queueId,
        ],
      );
    }
    return executor.runUpdate(statement, args);
  }
}
