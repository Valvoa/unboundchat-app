// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart'
    show QueryExecutor, QueryInterceptor, TransactionExecutor, Value;
import 'package:drift/native.dart' show SqliteException;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/test_database.dart';

import '../../../helpers/test_data_builders.dart';

part 'sync_initial_population_regressions.dart';

class _ToolDataPopulationFailure extends QueryInterceptor {
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.contains('FROM "tool_data"')) {
      throw StateError('injected tool_data population failure');
    }
    return executor.runSelect(statement, args);
  }
}

class _BusyQueueSelect extends QueryInterceptor {
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.contains('"sync_queue"')) {
      return Future.error(
        SqliteException(extendedResultCode: 5, message: 'busy'),
      );
    }
    return executor.runSelect(statement, args);
  }
}

/// Runs [body] and returns the `sync.queue_access` log lines it produced.
Future<List<String>> _queueAccessLines(Future<void> Function() body) async {
  final lines = <String>[];
  final originalDebugPrint = debugPrint;
  debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
  try {
    await body();
    await Future<void>.delayed(Duration.zero);
  } finally {
    debugPrint = originalDebugPrint;
  }
  return lines.where((line) => line.contains('sync.queue_access.')).toList();
}

void main() {
  _registerInitialPopulationRegressions();
  late AppDatabase db;
  late SyncQueueManager manager;

  setUp(() {
    db = createTestDatabase();
    manager = SyncQueueManager(db);
  });

  tearDown(() async {
    await db.close();
  });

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
    test('every persisted error remains retryable: $error', () async {
      var now = DateTime.utc(2026, 11, 12);
      manager = SyncQueueManager(db, now: () => now, retryJitter: () => 0);
      final id = await manager.enqueue(
        entityType: 'message',
        entityId: 1,
        operation: SyncOperation.create,
      );
      await (db.update(db.syncQueue)..where((t) => t.id.equals(id))).write(
        SyncQueueCompanion(errorMessage: Value(error), lastAttempt: Value(now)),
      );
      now = now.add(const Duration(seconds: 81));
      expect((await manager.getPendingOperations()).single.id, id);
    });
  }

  test('busy delay persists at a safe cap without spending retries', () async {
    var now = DateTime.utc(2026, 11, 12);
    manager = SyncQueueManager(db, now: () => now, retryJitter: () => 0);
    final id = await manager.enqueue(
      entityType: 'message',
      entityId: 1,
      operation: SyncOperation.create,
    );
    await db
        .update(db.syncQueue)
        .write(
          const SyncQueueCompanion(errorMessage: Value('original real error')),
        );
    for (final seconds in [80, 80, 80]) {
      final claim = await manager.claimForProcessing(
        await db.select(db.syncQueue).getSingle(),
      );
      expect(
        await manager.markNetworkFailed(id, 'server_busy', claimToken: claim),
        isTrue,
      );
      final row = await db.select(db.syncQueue).getSingle();
      expect(row.retryCount, 0);
      expect(row.errorMessage, 'original real error');
      // Restarting the manager must preserve eligibility.
      manager = SyncQueueManager(db, now: () => now, retryJitter: () => 0);
      now = now.add(Duration(seconds: seconds - 1));
      expect(await manager.getPendingOperations(), isEmpty);
      now = now.add(const Duration(seconds: 2));
      expect((await manager.getPendingOperations()).single.id, id);
    }
    expect(await manager.getWaitingCount(), 1);
  });

  test('shared admission schedule keeps stable jitter and injected clock', () {
    var now = DateTime.utc(2026, 11, 12);
    var samples = 0;
    final schedule = SyncRetrySchedule(
      now: () => now,
      retryJitter: () {
        samples++;
        return 1;
      },
    );
    expect(samples, SyncRetrySchedule.tierCount);
    for (var tier = 0; tier < SyncRetrySchedule.tierCount; tier++) {
      final delay = Duration(seconds: 6 * (1 << tier));
      expect(schedule.delayForAttempt(tier), delay);
      expect(schedule.delayForAttempt(tier), delay);
    }
    expect(samples, SyncRetrySchedule.tierCount);
    now = now.add(const Duration(seconds: 1));
    expect(schedule.now(), now);
  });

  group('SyncQueueManager', () {
    // ============ enqueue ============
    group('enqueue', () {
      test('returns positive id for new item', () async {
        final id = await manager.enqueue(
          entityType: 'message',
          entityId: 1,
          operation: SyncOperation.create,
        );
        expect(id, greaterThan(0));
      });

      test('stores all fields correctly', () async {
        final id = await manager.enqueue(
          entityType: 'conversation',
          entityId: 42,
          syncId: 'abc-123',
          operation: SyncOperation.update,
        );

        final items = await db.select(db.syncQueue).get();
        expect(items, hasLength(1));
        expect(items.first.id, id);
        expect(items.first.entityType, 'conversation');
        expect(items.first.entityId, 42);
        expect(items.first.syncId, 'abc-123');
        expect(items.first.operation, SyncOperation.update);
        expect(items.first.retryCount, 0);
        expect(items.first.lastAttempt, isNull);
      });

      test('skipIfExists returns -1 for duplicate entity', () async {
        await manager.enqueue(
          entityType: 'message',
          entityId: 10,
          operation: SyncOperation.create,
        );

        final duplicate = await manager.enqueue(
          entityType: 'message',
          entityId: 10,
          operation: SyncOperation.update,
          skipIfExists: true,
        );

        expect(duplicate, -1);
      });

      test(
        'coalesces duplicate snapshots regardless of skipIfExists',
        () async {
          final id = await manager.enqueue(
            entityType: 'message',
            entityId: 10,
            operation: SyncOperation.create,
          );

          final duplicate = await manager.enqueue(
            entityType: 'message',
            entityId: 10,
            operation: SyncOperation.update,
          );

          expect(id, greaterThan(0));
          expect(duplicate, -1);
          final queue = await db.select(db.syncQueue).get();
          expect(queue, hasLength(1));
          expect(queue.single.id, id);
          expect(queue.single.operation, SyncOperation.create);
        },
      );

      test(
        'waiting edits stay bounded per entity with counted diagnostics',
        () async {
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final conversation = await insertTestConversation(
            db,
            title: 'private-content-sentinel',
          );
          for (var i = 0; i < 100; i++) {
            await (db.update(
              db.conversations,
            )..where((row) => row.id.equals(conversation.id))).write(
              ConversationsCompanion(
                title: Value('private-content-sentinel-$i'),
              ),
            );
            await manager.enqueueConversation(
              conversationId: conversation.id,
              operation: i == 0 ? SyncOperation.create : SyncOperation.update,
            );
          }
          final queued = await db.select(db.syncQueue).get();
          expect(queued, hasLength(1));
          expect(queued.single.operation, SyncOperation.create);
          expect(
            (await db.select(db.conversations).get()).single.title,
            'private-content-sentinel-99',
          );
          final coalesced = lines.where(
            (line) => line.contains('step=coalesced'),
          );
          expect(coalesced, hasLength(99));
          expect(
            coalesced.every((line) => line.contains('coalescedCount=1')),
            isTrue,
          );
          expect(lines.join(), isNot(contains('private-content-sentinel')));
        },
      );

      test('delete supersedes a pending create snapshot', () async {
        await manager.enqueue(
          entityType: 'conversation',
          entityId: 11,
          operation: SyncOperation.create,
        );

        await manager.enqueue(
          entityType: 'conversation',
          entityId: 11,
          operation: SyncOperation.delete,
        );

        final queue = await db.select(db.syncQueue).get();
        expect(queue, hasLength(1));
        expect(queue.single.operation, SyncOperation.delete);
        expect(queue.single.syncId, isNull);
      });

      test(
        'delete over an attempted create retains an unknown insert base',
        () async {
          final conversation = await insertTestConversation(db);
          await manager.enqueueConversation(
            conversationId: conversation.id,
            operation: SyncOperation.create,
          );
          final create = (await db.select(db.syncQueue).get()).single;
          expect(await manager.claimForProcessing(create), isNotNull);

          await manager.enqueueConversation(
            conversationId: conversation.id,
            operation: SyncOperation.delete,
          );

          final queued = (await db.select(db.syncQueue).get()).single;
          expect(queued.operation, SyncOperation.delete);
          expect(queued.baseRevision, isNull);
          expect(queued.hasAttemptedWrite, isTrue);
          expect(await manager.hasAttemptedCreate(), isTrue);
        },
      );

      test(
        'resolved identity keeps an unattempted pending create as create',
        () async {
          await manager.enqueue(
            entityType: 'message',
            entityId: 12,
            operation: SyncOperation.create,
          );

          await manager.enqueue(
            entityType: 'message',
            entityId: 12,
            syncId: 'msg-12',
            operation: SyncOperation.update,
          );

          final queue = await db.select(db.syncQueue).get();
          expect(queue, hasLength(1));
          expect(queue.single.operation, SyncOperation.create);
          expect(queue.single.syncId, 'msg-12');
        },
      );
      test(
        'attempted tool create remains a create until pull confirms the server row',
        () async {
          final conversation = await insertTestConversation(db);
          final toolData = await insertTestToolData(
            db,
            conversationId: conversation.id,
          );
          final queueId = await manager.enqueueToolData(
            toolDataId: toolData.id,
            operation: SyncOperation.create,
          );
          final initial = (await db.select(db.syncQueue).get()).single;
          expect(await manager.hasAttemptedCreate(), isFalse);
          expect(await manager.claimForProcessing(initial), isNotNull);
          expect(await manager.hasAttemptedCreate(), isTrue);
          await manager.updateSyncId(queueId, 'tool-resolved');
          await (db.update(
            db.toolData,
          )..where((t) => t.id.equals(toolData.id))).write(
            const ToolDataCompanion(
              syncId: Value('tool-resolved'),
              localRevision: Value(2),
              pendingSync: Value(true),
            ),
          );

          await manager.enqueueToolData(
            toolDataId: toolData.id,
            operation: SyncOperation.update,
          );

          final queued = (await db.select(db.syncQueue).get()).single;
          expect(queued.operation, SyncOperation.create);
          expect(queued.syncId, 'tool-resolved');
          expect(queued.baseRevision, isNull);
          expect(queued.hasAttemptedWrite, isTrue);
        },
      );

      test(
        'entityTypesWithAttemptedCreates returns only qualifying types',
        () async {
          await insertTestSyncQueueItem(
            db,
            entityType: 'agent_run',
            entityId: 1,
            operation: SyncOperation.create,
            hasAttemptedWrite: true,
          );
          await insertTestSyncQueueItem(
            db,
            entityType: 'agent_run',
            entityId: 2,
            operation: SyncOperation.delete,
            hasAttemptedWrite: true,
          );
          await insertTestSyncQueueItem(
            db,
            entityType: 'message',
            entityId: 3,
            operation: SyncOperation.delete,
            baseRevision: 1,
            hasAttemptedWrite: true,
          );
          await insertTestSyncQueueItem(
            db,
            entityType: 'conversation',
            entityId: 4,
            operation: SyncOperation.update,
            hasAttemptedWrite: true,
          );
          await insertTestSyncQueueItem(
            db,
            entityType: 'folder',
            entityId: 5,
            operation: SyncOperation.create,
          );

          expect(await manager.entityTypesWithAttemptedCreates(), {
            'agent_run',
          });
        },
      );

      test('retains the original server base across coalesced edits', () async {
        final conversation = await insertTestConversation(db);
        await (db.update(
          db.conversations,
        )..where((t) => t.id.equals(conversation.id))).write(
          const ConversationsCompanion(
            syncId: Value('conv-base'),
            localRevision: Value(4),
            pendingSync: Value(true),
          ),
        );

        await manager.enqueueConversation(
          conversationId: conversation.id,
          syncId: 'conv-base',
          operation: SyncOperation.update,
        );
        await (db.update(db.conversations)
              ..where((t) => t.id.equals(conversation.id)))
            .write(const ConversationsCompanion(localRevision: Value(5)));
        await manager.enqueueConversation(
          conversationId: conversation.id,
          syncId: 'conv-base',
          operation: SyncOperation.update,
        );

        final queued = (await db.select(db.syncQueue).get()).single;
        expect(queued.baseRevision, 3);
      });

      test('claims persist that the snapshot reached a server write', () async {
        final item = await insertTestSyncQueueItem(
          db,
          entityType: 'conversation',
          entityId: 14,
          baseRevision: 3,
        );

        expect(item.hasAttemptedWrite, isFalse);
        expect(await manager.claimForProcessing(item), isNotNull);

        final claimed = await (db.select(
          db.syncQueue,
        )..where((t) => t.id.equals(item.id))).getSingle();
        expect(claimed.hasAttemptedWrite, isTrue);
        expect(claimed.baseRevision, 3);
      });

      test(
        'coalesced edits retain an attempted snapshot server base',
        () async {
          final conversation = await insertTestConversation(db);
          await (db.update(
            db.conversations,
          )..where((t) => t.id.equals(conversation.id))).write(
            const ConversationsCompanion(
              syncId: Value('conv-attempted'),
              localRevision: Value(4),
              pendingSync: Value(true),
            ),
          );
          await manager.enqueueConversation(
            conversationId: conversation.id,
            syncId: 'conv-attempted',
            operation: SyncOperation.update,
          );
          final initial = (await db.select(db.syncQueue).get()).single;
          expect(await manager.claimForProcessing(initial), isNotNull);

          await (db.update(db.conversations)
                ..where((t) => t.id.equals(conversation.id)))
              .write(const ConversationsCompanion(localRevision: Value(5)));
          await manager.enqueueConversation(
            conversationId: conversation.id,
            syncId: 'conv-attempted',
            operation: SyncOperation.update,
          );

          final queued = (await db.select(db.syncQueue).get()).single;
          expect(queued.baseRevision, 3);
          expect(queued.hasAttemptedWrite, isTrue);
        },
      );

      test('coalesced legacy edits keep an unknown server base', () async {
        final conversation = await insertTestConversation(db);
        await (db.update(
          db.conversations,
        )..where((t) => t.id.equals(conversation.id))).write(
          const ConversationsCompanion(
            syncId: Value('conv-legacy'),
            localRevision: Value(6),
            pendingSync: Value(true),
          ),
        );
        await insertTestSyncQueueItem(
          db,
          entityType: 'conversation',
          entityId: conversation.id,
          syncId: 'conv-legacy',
          operation: SyncOperation.update,
          hasAttemptedWrite: true,
        );

        await manager.enqueueConversation(
          conversationId: conversation.id,
          syncId: 'conv-legacy',
          operation: SyncOperation.update,
        );

        final queued = (await db.select(db.syncQueue).get()).single;
        expect(queued.baseRevision, isNull);
        expect(queued.hasAttemptedWrite, isTrue);
      });

      test(
        'advances an unknown base after a matching server acknowledgement',
        () async {
          final item = await insertTestSyncQueueItem(
            db,
            entityType: 'conversation',
            entityId: 15,
            operation: SyncOperation.update,
            hasAttemptedWrite: true,
          );

          expect(
            await manager.advanceEntityBaseRevisionAfterAck(
              entityType: 'conversation',
              entityId: 15,
              expectedBaseRevision: null,
              acknowledgedRevision: 7,
            ),
            isTrue,
          );

          final rebased = await (db.select(
            db.syncQueue,
          )..where((t) => t.id.equals(item.id))).getSingle();
          expect(rebased.baseRevision, 7);
          expect(rebased.hasAttemptedWrite, isFalse);
        },
      );

      test('normalizes duplicate rows created by older clients', () async {
        await insertTestSyncQueueItem(
          db,
          entityType: 'conversation',
          entityId: 13,
          operation: SyncOperation.create,
        );
        await insertTestSyncQueueItem(
          db,
          entityType: 'conversation',
          entityId: 13,
          operation: SyncOperation.delete,
        );

        final pending = await manager.getPendingOperations();

        expect(pending, hasLength(1));
        expect(pending.single.entityType, 'conversation');
        expect(pending.single.entityId, 13);
        expect(pending.single.operation, SyncOperation.delete);
        expect(await db.select(db.syncQueue).get(), hasLength(1));
      });

      test('enqueueMessage delegates with entityType message', () async {
        final id = await manager.enqueueMessage(
          messageId: 5,
          syncId: 'msg-sync',
          operation: SyncOperation.create,
        );
        expect(id, greaterThan(0));

        final items = await db.select(db.syncQueue).get();
        expect(items.first.entityType, 'message');
        expect(items.first.entityId, 5);
        expect(items.first.syncId, 'msg-sync');
      });

      test(
        'enqueueConversation delegates with entityType conversation',
        () async {
          final id = await manager.enqueueConversation(
            conversationId: 7,
            operation: SyncOperation.update,
          );
          expect(id, greaterThan(0));

          final items = await db.select(db.syncQueue).get();
          expect(items.first.entityType, 'conversation');
          expect(items.first.entityId, 7);
        },
      );

      test('enqueueToolData delegates with entityType tool_data', () async {
        final id = await manager.enqueueToolData(
          toolDataId: 9,
          operation: SyncOperation.create,
        );
        expect(id, greaterThan(0));

        final items = await db.select(db.syncQueue).get();
        expect(items.first.entityType, 'tool_data');
        expect(items.first.entityId, 9);
      });

      test(
        'enqueueAgentRun stores the run identity and supports coalescing',
        () async {
          final id = await manager.enqueueAgentRun(
            runId: 17,
            syncId: 'run-sync-17',
            operation: SyncOperation.create,
          );
          final duplicate = await manager.enqueueAgentRun(
            runId: 17,
            syncId: 'run-sync-17',
            operation: SyncOperation.update,
            skipIfExists: true,
          );

          expect(id, greaterThan(0));
          expect(duplicate, -1);
          final item = (await db.select(db.syncQueue).get()).single;
          expect(item.entityType, 'agent_run');
          expect(item.entityId, 17);
          expect(item.syncId, 'run-sync-17');
          expect(item.operation, SyncOperation.create);
        },
      );
    });

    // ============ getPendingOperations — dependency ordering ============
    group('getPendingOperations - dependency ordering', () {
      test('folders come before conversations', () async {
        await insertTestSyncQueueItem(
          db,
          entityType: 'conversation',
          entityId: 1,
        );
        await insertTestSyncQueueItem(db, entityType: 'folder', entityId: 2);

        final ops = await manager.getPendingOperations();
        expect(ops[0].entityType, 'folder');
        expect(ops[1].entityType, 'conversation');
      });

      test('conversations come before messages', () async {
        await insertTestSyncQueueItem(db, entityType: 'message', entityId: 1);
        await insertTestSyncQueueItem(
          db,
          entityType: 'conversation',
          entityId: 2,
        );

        final ops = await manager.getPendingOperations();
        expect(ops[0].entityType, 'conversation');
        expect(ops[1].entityType, 'message');
      });

      test('messages come before tool_data', () async {
        await insertTestSyncQueueItem(db, entityType: 'tool_data', entityId: 1);
        await insertTestSyncQueueItem(db, entityType: 'message', entityId: 2);

        final ops = await manager.getPendingOperations();
        expect(ops[0].entityType, 'message');
        expect(ops[1].entityType, 'tool_data');
      });

      test('tool_data comes before attachments', () async {
        await insertTestSyncQueueItem(
          db,
          entityType: 'attachment',
          entityId: 1,
        );
        await insertTestSyncQueueItem(db, entityType: 'tool_data', entityId: 2);

        final ops = await manager.getPendingOperations();
        expect(ops[0].entityType, 'tool_data');
        expect(ops[1].entityType, 'attachment');
      });

      test(
        'conversation, message, agent_run, attachment dependency order',
        () async {
          await insertTestSyncQueueItem(
            db,
            entityType: 'attachment',
            entityId: 1,
          );
          await insertTestSyncQueueItem(
            db,
            entityType: 'agent_run',
            entityId: 2,
          );
          await insertTestSyncQueueItem(db, entityType: 'message', entityId: 3);
          await insertTestSyncQueueItem(
            db,
            entityType: 'conversation',
            entityId: 4,
          );

          final ops = await manager.getPendingOperations();
          expect(ops.map((operation) => operation.entityType), [
            'conversation',
            'message',
            'agent_run',
            'attachment',
          ]);
        },
      );

      test('within same type, orders by createdAt', () async {
        // Insert two messages; SQLite currentDateAndTime has 1s
        // resolution, so we rely on insertion order for items
        // created within the same second.
        await insertTestSyncQueueItem(db, entityType: 'message', entityId: 100);
        await insertTestSyncQueueItem(db, entityType: 'message', entityId: 200);

        final ops = await manager.getPendingOperations();
        expect(ops[0].entityId, 100);
        expect(ops[1].entityId, 200);
      });

      test('respects limit parameter', () async {
        await insertTestSyncQueueItem(db, entityType: 'message', entityId: 1);
        await insertTestSyncQueueItem(db, entityType: 'message', entityId: 2);
        await insertTestSyncQueueItem(db, entityType: 'message', entityId: 3);

        final ops = await manager.getPendingOperations(limit: 2);
        expect(ops, hasLength(2));
      });
    });

    // ============ getPendingOperations — retry and backoff ============
    group('getPendingOperations - retry and backoff', () {
      test('returns items that have never been attempted', () async {
        await insertTestSyncQueueItem(db, entityType: 'message', entityId: 1);

        final ops = await manager.getPendingOperations();
        expect(ops, hasLength(1));
        expect(ops.first.lastAttempt, isNull);
      });

      test('excludes items past maxRetries', () async {
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
          retryCount: SyncQueueManager.maxRetries,
          lastAttempt: DateTime.now().subtract(const Duration(hours: 1)),
        );

        final ops = await manager.getPendingOperations();
        expect(ops, isEmpty);
      });

      test('excludes items still in backoff window', () async {
        // retryCount=1 means backoff = 5 * 2^1 = 10s.
        // lastAttempt = now means still within backoff.
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
          retryCount: 1,
          lastAttempt: DateTime.now(),
        );

        final ops = await manager.getPendingOperations();
        expect(ops, isEmpty);
      });
      test(
        'backoff-heavy queue head does not starve later ready work',
        () async {
          final now = DateTime.now();
          for (var i = 0; i < 50; i++) {
            await insertTestSyncQueueItem(
              db,
              entityType: 'folder',
              entityId: i,
              retryCount: 1,
              lastAttempt: now,
            );
          }
          await insertTestSyncQueueItem(
            db,
            entityType: 'attachment',
            entityId: 999,
          );

          final ops = await manager.getPendingOperations(limit: 50);

          expect(ops, hasLength(1));
          expect(ops.single.entityType, 'attachment');
          expect(ops.single.entityId, 999);
        },
      );

      test('returns items whose backoff has elapsed', () async {
        // retryCount=1 means backoff = 10s.
        // lastAttempt 1 hour ago means backoff has long elapsed.
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
          retryCount: 1,
          lastAttempt: DateTime.now().subtract(const Duration(hours: 1)),
        );

        final ops = await manager.getPendingOperations();
        expect(ops, hasLength(1));
      });
    });

    // ============ markCompleted / markFailed / markNetworkFailed ============
    group('markCompleted / markFailed / markNetworkFailed', () {
      test('markCompleted removes item from queue', () async {
        final item = await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
        );

        await manager.markCompleted(item.id);

        final remaining = await db.select(db.syncQueue).get();
        expect(remaining, isEmpty);
      });

      test('markFailed increments retryCount and sets error', () async {
        final item = await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
        );

        await manager.markFailed(item.id, 'Server error 500');

        final updated = await (db.select(
          db.syncQueue,
        )..where((t) => t.id.equals(item.id))).getSingle();
        expect(updated.retryCount, 1);
        expect(updated.errorMessage, 'Server error 500');
        expect(updated.lastAttempt, isNotNull);
      });

      test('markNetworkFailed does NOT increment retryCount', () async {
        final item = await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
        );

        await manager.markNetworkFailed(item.id, 'No internet');

        final updated = await (db.select(
          db.syncQueue,
        )..where((t) => t.id.equals(item.id))).getSingle();
        expect(updated.retryCount, 0);
        expect(updated.errorMessage, contains('Network'));
      });

      test('markNetworkFailed still sets lastAttempt', () async {
        final now = DateTime.utc(2026, 11, 12);
        manager = SyncQueueManager(db, now: () => now);
        final item = await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
        );

        await manager.markNetworkFailed(item.id, 'Connection refused');

        final updated = await (db.select(
          db.syncQueue,
        )..where((t) => t.id.equals(item.id))).getSingle();
        expect(updated.lastAttempt, isNotNull);
        expect(updated.lastAttempt!.isAtSameMomentAs(now), isTrue);
      });

      test('network-failed item remains quickly retryable '
          '(retryCount stays 0)', () async {
        final item = await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
        );

        // Fail via network 3 times
        for (var i = 0; i < 3; i++) {
          await manager.markNetworkFailed(item.id, 'timeout');
        }

        final updated = await (db.select(
          db.syncQueue,
        )..where((t) => t.id.equals(item.id))).getSingle();
        // retryCount should still be 0 — network failures
        // don't burn retry budget
        expect(updated.retryCount, 0);
      });

      test('markFailed multiple times accumulates retryCount', () async {
        final item = await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
        );

        await manager.markFailed(item.id, 'error 1');
        await manager.markFailed(item.id, 'error 2');
        await manager.markFailed(item.id, 'error 3');

        final updated = await (db.select(
          db.syncQueue,
        )..where((t) => t.id.equals(item.id))).getSingle();
        expect(updated.retryCount, 3);
        expect(updated.errorMessage, 'error 3');
      });

      test('markCompleted for one item leaves others intact', () async {
        final item1 = await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
        );
        await insertTestSyncQueueItem(db, entityType: 'message', entityId: 2);

        await manager.markCompleted(item1.id);

        final remaining = await db.select(db.syncQueue).get();
        expect(remaining, hasLength(1));
        expect(remaining.first.entityId, 2);
      });
    });

    group('count query error handling', () {
      test('getPendingOperations surfaces a database failure', () async {
        final databaseError = StateError('pending queue query failed');

        await expectLater(
          db.runWithInterceptor(
            manager.getPendingOperations,
            interceptor: _FailingPendingQueueSelectInterceptor(databaseError),
          ),
          throwsA(same(databaseError)),
        );
      });

      test('getAllPending surfaces a database failure', () async {
        final databaseError = StateError('all pending queue query failed');

        await expectLater(
          db.runWithInterceptor(
            manager.getAllPending,
            interceptor: _FailingPendingQueueSelectInterceptor(databaseError),
          ),
          throwsA(same(databaseError)),
        );
      });

      test(
        'getWaitingCount returns zero when the database is closed',
        () async {
          await db.close();

          expect(await manager.getWaitingCount(), 0);
        },
      );

      test(
        'getPendingCount returns zero when the database is closed',
        () async {
          await db.close();

          expect(await manager.getPendingCount(), 0);
        },
      );

      test(
        'hasPendingOperations returns false when the database is closed',
        () async {
          await db.close();

          expect(await manager.hasPendingOperations(), isFalse);
        },
      );
    });

    // ============ closed database during display reads ============
    group('display reads on a retired database', () {
      final reads = <String, Future<Object> Function(SyncQueueManager)>{
        'get_stats': (manager) => manager.getStats(),
        'get_pending_count': (manager) => manager.getPendingCount(),
      };

      for (final MapEntry(key: action, value: read) in reads.entries) {
        test(
          '$action on a closed database is a trace, not a failure',
          () async {
            // Drift opens lazily: only a database that was open can be closed.
            await db.customSelect('SELECT 1').get();
            await db.close();

            final lines = await _queueAccessLines(
              () => expectLater(read(manager), throwsStateError),
            );

            expect(lines, hasLength(1));
            expect(lines.single, contains('event=sync.queue_access.trace'));
            expect(lines.single, contains('action=$action'));
            expect(lines.single, contains('reason=database_closed'));
            expect(lines.single, contains('errorCode=sync_database_closed'));
          },
        );

        test('$action on a busy database still reports a failure', () async {
          final lines = await _queueAccessLines(
            () => expectLater(
              db.runWithInterceptor(
                () => read(manager),
                interceptor: _BusyQueueSelect(),
              ),
              throwsA(isA<SqliteException>()),
            ),
          );

          expect(lines, hasLength(1));
          expect(lines.single, contains('event=sync.queue_access.failed'));
          expect(lines.single, contains('action=$action'));
          expect(lines.single, contains('errorCode=sync_queue_database_busy'));
        });
      }
    });

    // ============ getStats ============
    group('getStats', () {
      test('empty queue returns zeros', () async {
        final stats = await manager.getStats();
        expect(stats.pendingCount, 0);
        expect(stats.failedCount, 0);
        expect(stats.totalCount, 0);
        expect(stats.countByEntityType, isEmpty);
        expect(stats.countByOperation, isEmpty);
      });

      test('counts pending vs failed correctly', () async {
        // 2 pending items (retryCount < maxRetries)
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
          retryCount: 0,
        );
        await insertTestSyncQueueItem(
          db,
          entityType: 'conversation',
          entityId: 2,
          retryCount: 3,
        );
        // 1 failed item (retryCount >= maxRetries)
        await insertTestSyncQueueItem(
          db,
          entityType: 'folder',
          entityId: 3,
          retryCount: SyncQueueManager.maxRetries,
          lastAttempt: DateTime.now(),
        );

        final stats = await manager.getStats();
        expect(stats.pendingCount, 2);
        expect(stats.failedCount, 1);
        expect(stats.totalCount, 3);
      });

      test('reports an item when its retry budget is exhausted', () async {
        final item = await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 4,
        );

        for (var retry = 0; retry < SyncQueueManager.maxRetries; retry++) {
          expect(await manager.markFailed(item.id, 'server failure'), isTrue);
        }

        final stats = await manager.getStats();
        expect(stats.pendingCount, 0);
        expect(stats.failedCount, 1);
        expect(stats.totalCount, 1);
        expect(await manager.getFailedOperations(), hasLength(1));
      });

      test('groups by entityType and operation', () async {
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
          operation: SyncOperation.create,
        );
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 2,
          operation: SyncOperation.update,
        );
        await insertTestSyncQueueItem(
          db,
          entityType: 'folder',
          entityId: 3,
          operation: SyncOperation.create,
        );

        final stats = await manager.getStats();
        expect(stats.countByEntityType['message'], 2);
        expect(stats.countByEntityType['folder'], 1);
        expect(stats.countByOperation['create'], 2);
        expect(stats.countByOperation['update'], 1);
      });
    });

    // ============ cleanup and resetFailedOperations ============
    group('cleanup and resetFailedOperations', () {
      test('cleanup retains old non-audited failures past cutoff', () async {
        // Failed item with old lastAttempt
        await insertTestSyncQueueItem(
          db,
          entityType: 'folder',
          entityId: 1,
          retryCount: SyncQueueManager.maxRetries,
          lastAttempt: DateTime.now().subtract(const Duration(days: 60)),
        );

        final deleted = await manager.cleanup();
        expect(deleted, 0);

        final remaining = await db.select(db.syncQueue).get();
        expect(remaining, hasLength(1));
      });

      test('cleanup preserves recent failed and pending items', () async {
        // Recent failed item (within 30-day default)
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
          retryCount: SyncQueueManager.maxRetries,
          lastAttempt: DateTime.now().subtract(const Duration(hours: 1)),
        );
        // Pending item
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 2,
          retryCount: 0,
        );

        final deleted = await manager.cleanup();
        expect(deleted, 0);

        final remaining = await db.select(db.syncQueue).get();
        expect(remaining, hasLength(2));
      });

      test(
        'resetFailedOperations makes failed items immediately eligible',
        () async {
          await insertTestSyncQueueItem(
            db,
            entityType: 'message',
            entityId: 1,
            retryCount: SyncQueueManager.maxRetries,
            errorMessage: 'some error',
            lastAttempt: DateTime.now(),
          );

          await manager.resetFailedOperations();

          final items = await db.select(db.syncQueue).get();
          expect(items.first.retryCount, 0);
          expect(items.first.lastAttempt, isNull);
          expect(items.first.errorMessage, isNull);
          expect(await manager.getPendingOperations(), hasLength(1));
        },
      );

      test('resetFailedOperations does not affect pending items', () async {
        // Pending item (retryCount=2 < maxRetries)
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
          retryCount: 2,
          errorMessage: 'transient error',
        );

        await manager.resetFailedOperations();

        final items = await db.select(db.syncQueue).get();
        // Should remain unchanged since retryCount < maxRetries
        expect(items.first.retryCount, 2);
        expect(items.first.errorMessage, 'transient error');
      });
    });

    // ============ autoRecoverStuckItems ============
    group('autoRecoverStuckItems', () {
      test(
        'retry-exhausted work stays pending and becomes eligible after cooldown',
        () async {
          await insertTestSyncQueueItem(
            db,
            entityType: 'message',
            entityId: 1,
            retryCount: SyncQueueManager.maxRetries,
            lastAttempt: DateTime.now().subtract(const Duration(minutes: 30)),
          );

          expect(await manager.getPendingCount(), 1);
          expect(
            await manager.autoRecoverStuckItems(
              cooldown: const Duration(minutes: 10),
            ),
            1,
          );
          expect(await manager.getPendingOperations(), hasLength(1));
        },
      );

      test('recovers items past maxRetries AND past cooldown', () async {
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
          retryCount: SyncQueueManager.maxRetries,
          lastAttempt: DateTime.now().subtract(const Duration(minutes: 30)),
          errorMessage: 'transient error',
        );

        final recovered = await manager.autoRecoverStuckItems(
          cooldown: const Duration(minutes: 10),
        );
        expect(recovered, 1);

        final items = await db.select(db.syncQueue).get();
        expect(items.first.retryCount, 0);
        expect(items.first.errorMessage, isNull);
      });

      test('does not recover items still within cooldown', () async {
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
          retryCount: SyncQueueManager.maxRetries,
          lastAttempt: DateTime.now().subtract(const Duration(minutes: 2)),
        );

        final recovered = await manager.autoRecoverStuckItems(
          cooldown: const Duration(minutes: 10),
        );
        expect(recovered, 0);

        final items = await db.select(db.syncQueue).get();
        expect(items.first.retryCount, SyncQueueManager.maxRetries);
      });

      test('does not recover items with retryCount < maxRetries', () async {
        // This item has retries left — it's not "stuck"
        await insertTestSyncQueueItem(
          db,
          entityType: 'message',
          entityId: 1,
          retryCount: 2,
          lastAttempt: DateTime.now().subtract(const Duration(minutes: 30)),
        );

        final recovered = await manager.autoRecoverStuckItems(
          cooldown: const Duration(minutes: 10),
        );
        expect(recovered, 0);

        final items = await db.select(db.syncQueue).get();
        expect(items.first.retryCount, 2);
      });
    });

    group('clearAllSyncIds', () {
      test('clears every local sync identity used by sync reset', () async {
        final folder = await insertTestFolder(
          db,
          name: 'Synced folder',
          syncId: 'folder-sync',
        );
        final conv = await insertTestConversation(
          db,
          title: 'Synced conv',
          folderId: folder.id,
          syncId: 'conv-sync',
        );
        final msg = await insertTestMessage(
          db,
          conversationId: conv.id,
          syncId: 'msg-sync',
        );
        await db
            .into(db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: msg.id,
                filePath: 'C:/tmp/file.txt',
                fileName: 'file.txt',
                type: AttachmentType.document,
                fileSize: 12,
                syncId: const Value('attachment-sync'),
              ),
            );
        final toolData = await insertTestToolData(
          db,
          conversationId: conv.id,
          syncId: 'tool-sync',
        );
        final costId = await db
            .into(db.costEvents)
            .insert(
              CostEventsCompanion.insert(
                apiKeyHash: 'key-hash',
                modelId: 'test/model',
                cost: 0.01,
                syncId: const Value('cost-sync'),
                pendingSync: const Value(false),
              ),
            );

        await manager.clearAllSyncIds();

        expect(
          (await (db.select(
            db.folders,
          )..where((t) => t.id.equals(folder.id))).getSingle()).syncId,
          isNull,
        );
        expect(
          (await (db.select(
            db.conversations,
          )..where((t) => t.id.equals(conv.id))).getSingle()).syncId,
          isNull,
        );
        expect(
          (await (db.select(
            db.messages,
          )..where((t) => t.id.equals(msg.id))).getSingle()).syncId,
          isNull,
        );
        expect(
          (await (db.select(
            db.toolData,
          )..where((t) => t.id.equals(toolData.id))).getSingle()).syncId,
          isNull,
        );
        final cost = await (db.select(
          db.costEvents,
        )..where((t) => t.id.equals(costId))).getSingle();
        expect(cost.syncId, isNull);
        expect(cost.pendingSync, isTrue);
        expect((await db.select(db.attachments).get()).single.syncId, isNull);
      });

      test(
        'leaves non-local and orphan conversation message state untouched',
        () async {
          final hermes = await insertTestConversation(
            db,
            title: 'Hermes chat',
            syncId: 'stale-hermes-conversation-sync',
          );
          await (db.update(
            db.conversations,
          )..where((table) => table.id.equals(hermes.id))).write(
            const ConversationsCompanion(
              kind: Value(ConversationKind.hermesRelay),
              pendingSync: Value(false),
            ),
          );
          final message = await insertTestMessage(
            db,
            conversationId: hermes.id,
            syncId: 'stale-hermes-message-sync',
          );
          await (db.update(db.messages)
                ..where((table) => table.id.equals(message.id)))
              .write(const MessagesCompanion(pendingSync: Value(false)));
          late final Message orphanMessage;
          await db.customStatement('PRAGMA foreign_keys = OFF');
          try {
            orphanMessage = await insertTestMessage(
              db,
              conversationId: 999999,
              syncId: 'stale-orphan-message-sync',
            );
          } finally {
            await db.customStatement('PRAGMA foreign_keys = ON');
          }

          await manager.clearAllSyncIds();

          final retainedConversation = await (db.select(
            db.conversations,
          )..where((table) => table.id.equals(hermes.id))).getSingle();
          final retainedMessage = await (db.select(
            db.messages,
          )..where((table) => table.id.equals(message.id))).getSingle();
          final retainedOrphan = await (db.select(
            db.messages,
          )..where((table) => table.id.equals(orphanMessage.id))).getSingle();
          expect(retainedConversation.syncId, 'stale-hermes-conversation-sync');
          expect(retainedConversation.pendingSync, isFalse);
          expect(retainedMessage.syncId, 'stale-hermes-message-sync');
          expect(retainedMessage.pendingSync, isFalse);
          expect(retainedOrphan.syncId, 'stale-orphan-message-sync');
          expect(retainedOrphan.pendingSync, isFalse);
        },
      );
    });

    // ============ enqueueAllForInitialSync ============
    group('enqueueAllForInitialSync', () {
      test('enqueues unsynced folders, conversations, and messages', () async {
        // Create data without syncIds (unsynced)
        await insertTestFolder(db, name: 'Unsync Folder');
        final conv = await insertTestConversation(db, title: 'Unsync Conv');
        await insertTestMessage(
          db,
          conversationId: conv.id,
          content: 'Unsync Msg',
        );
        await insertTestToolData(db, conversationId: conv.id);
        await db
            .into(db.costEvents)
            .insert(
              CostEventsCompanion.insert(
                apiKeyHash: 'key-hash',
                modelId: 'test/model',
                cost: 0.01,
              ),
            );

        final count = await manager.enqueueAllForInitialSync();
        expect(count, 5);

        final queue = await db.select(db.syncQueue).get();
        final types = queue.map((q) => q.entityType).toSet();
        expect(
          types,
          containsAll([
            'folder',
            'conversation',
            'message',
            'tool_data',
            'cost_event',
          ]),
        );
      });

      test('skips items with existing syncId and soft-deleted items', () async {
        // Already synced folder (has syncId)
        await insertTestFolder(db, name: 'Synced', syncId: 'existing-sync-id');
        // Soft-deleted conversation
        await insertTestConversation(db, title: 'Deleted', isDeleted: true);
        // Valid unsynced conversation
        final conv = await insertTestConversation(db, title: 'New');
        await insertTestMessage(db, conversationId: conv.id, content: 'Hi');

        final count = await manager.enqueueAllForInitialSync();
        // Only the unsynced, non-deleted conv + message
        expect(count, 2);
      });

      test('returns count of newly enqueued items', () async {
        // Empty DB — nothing to sync
        final count = await manager.enqueueAllForInitialSync();
        expect(count, 0);
      });

      test(
        'only enqueues messages with an existing live local parent',
        () async {
          final local = await insertTestConversation(db, title: 'Local chat');
          final localMessage = await insertTestMessage(
            db,
            conversationId: local.id,
          );
          final hermes = await insertTestConversation(db, title: 'Hermes chat');
          await (db.update(
            db.conversations,
          )..where((table) => table.id.equals(hermes.id))).write(
            const ConversationsCompanion(
              kind: Value(ConversationKind.hermesRelay),
            ),
          );
          final hermesMessage = await insertTestMessage(
            db,
            conversationId: hermes.id,
          );
          final deletedParent = await insertTestConversation(
            db,
            title: 'Deleted local chat',
            isDeleted: true,
          );
          final deletedParentMessage = await insertTestMessage(
            db,
            conversationId: deletedParent.id,
          );
          late final Message orphanMessage;
          await db.customStatement('PRAGMA foreign_keys = OFF');
          try {
            orphanMessage = await insertTestMessage(db, conversationId: 999999);
          } finally {
            await db.customStatement('PRAGMA foreign_keys = ON');
          }

          expect(await manager.enqueueAllForInitialSync(), 2);
          final queue = await db.select(db.syncQueue).get();
          expect(
            queue.map((item) => (item.entityType, item.entityId)),
            containsAll([
              ('conversation', local.id),
              ('message', localMessage.id),
            ]),
          );
          final queuedEntities = queue
              .map((item) => (item.entityType, item.entityId))
              .toList();
          expect(queuedEntities, isNot(contains(('conversation', hermes.id))));
          expect(
            queuedEntities,
            isNot(contains(('message', hermesMessage.id))),
          );
          expect(
            queuedEntities,
            isNot(contains(('conversation', deletedParent.id))),
          );
          expect(
            queuedEntities,
            isNot(contains(('message', deletedParentMessage.id))),
          );
          expect(
            queuedEntities,
            isNot(contains(('message', orphanMessage.id))),
          );
        },
      );

      test(
        'direct enqueue cleans stale Hermes queue and pending flags',
        () async {
          final hermes = await insertTestConversation(db, title: 'Hermes chat');
          await (db.update(
            db.conversations,
          )..where((table) => table.id.equals(hermes.id))).write(
            const ConversationsCompanion(
              kind: Value(ConversationKind.hermesRelay),
              pendingSync: Value(true),
            ),
          );
          final message = await insertTestMessage(
            db,
            conversationId: hermes.id,
          );
          await (db.update(db.messages)
                ..where((table) => table.id.equals(message.id)))
              .write(const MessagesCompanion(pendingSync: Value(true)));
          await db.batch((batch) {
            batch.insert(
              db.syncQueue,
              SyncQueueCompanion.insert(
                entityType: 'conversation',
                entityId: hermes.id,
                operation: SyncOperation.create,
              ),
            );
            batch.insert(
              db.syncQueue,
              SyncQueueCompanion.insert(
                entityType: 'message',
                entityId: message.id,
                operation: SyncOperation.create,
              ),
            );
            batch.insert(
              db.syncQueue,
              SyncQueueCompanion.insert(
                entityType: 'conversation',
                entityId: hermes.id,
                operation: SyncOperation.update,
              ),
            );
            batch.insert(
              db.syncQueue,
              SyncQueueCompanion.insert(
                entityType: 'message',
                entityId: message.id,
                operation: SyncOperation.update,
              ),
            );
          });

          expect(
            await manager.enqueueConversation(
              conversationId: hermes.id,
              operation: SyncOperation.create,
            ),
            -1,
          );
          expect(
            await manager.enqueueMessage(
              messageId: message.id,
              operation: SyncOperation.create,
            ),
            -1,
          );
          expect(await db.select(db.syncQueue).get(), isEmpty);
          expect(
            (await (db.select(
                  db.conversations,
                )..where((table) => table.id.equals(hermes.id))).getSingle())
                .pendingSync,
            isFalse,
          );
          expect(
            (await (db.select(
                  db.messages,
                )..where((table) => table.id.equals(message.id))).getSingle())
                .pendingSync,
            isFalse,
          );
        },
      );

      test('surfaces a partial enqueue failure to the setup caller', () async {
        await insertTestFolder(db, name: 'Queued before failure');
        final conversation = await insertTestConversation(
          db,
          title: 'Tool parent',
        );
        await insertTestToolData(db, conversationId: conversation.id);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await expectLater(
          db.runWithInterceptor(
            manager.enqueueAllForInitialSync,
            interceptor: _ToolDataPopulationFailure(),
          ),
          throwsA(isA<StateError>()),
        );

        expect(
          logs.any(
            (line) => line.contains('event=sync.queue_population.failed'),
          ),
          isTrue,
        );
        final queue = await db.select(db.syncQueue).get();
        expect(queue.map((item) => item.entityType), contains('folder'));
        expect(
          queue.map((item) => item.entityType),
          isNot(contains('tool_data')),
        );
      });
    });
  });

  group('callers without the held delete keep the pre-hold contract', () {
    // "Clear all data", message, tool data, agent memory and folder deletes.
    for (final entityType in [
      'conversation',
      'message',
      'tool_data',
      'agent_memory',
      'folder',
    ]) {
      test(
        '$entityType: an unidentified attempted create is refused',
        () async {
          await insertTestSyncQueueItem(
            db,
            entityType: entityType,
            entityId: 7,
            operation: SyncOperation.create,
            hasAttemptedWrite: true,
          );

          await expectLater(
            manager.prepareDeleteForEntity(
              entityType: entityType,
              entityId: 7,
              localSyncId: null,
            ),
            throwsA(
              isA<StateError>().having(
                (error) => error.message,
                'message',
                'SYNC_CREATE_IDENTITY_RECOVERY_REQUIRED:$entityType:7',
              ),
            ),
          );
          expect(await db.select(db.syncQueue).get(), hasLength(1));
        },
      );

      test('$entityType: an unattempted create is purged', () async {
        await insertTestSyncQueueItem(
          db,
          entityType: entityType,
          entityId: 7,
          operation: SyncOperation.create,
        );
        await insertTestSyncQueueItem(
          db,
          entityType: entityType,
          entityId: 7,
          syncId: 'remote-7',
          operation: SyncOperation.update,
          hasAttemptedWrite: true,
        );

        final plan = await manager.prepareDeleteForEntity(
          entityType: entityType,
          entityId: 7,
          localSyncId: null,
        );

        expect(plan.hardDelete, isTrue);
        expect(await db.select(db.syncQueue).get(), isEmpty);
      });
    }

    test('a conversation delete keeps a blank queued id', () async {
      await insertTestSyncQueueItem(
        db,
        entityType: 'conversation',
        entityId: 7,
        syncId: '',
        operation: SyncOperation.update,
        hasAttemptedWrite: true,
      );

      await manager.enqueueConversation(
        conversationId: 7,
        operation: SyncOperation.delete,
      );

      final row = (await db.select(db.syncQueue).get()).single;
      expect(row.operation, SyncOperation.delete);
      expect(row.syncId, '');
    });
  });
}

class _FailingPendingQueueSelectInterceptor extends QueryInterceptor {
  _FailingPendingQueueSelectInterceptor(this.error);

  final Object error;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('FROM "sync_queue"') &&
        statement.contains('"retry_count" < ?')) {
      throw error;
    }
    return executor.runSelect(statement, args);
  }
}
