// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/settings/data/repositories/cost_event_repository.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/test_database.dart';

class _FailingCostEventQueueManager extends SyncQueueManager {
  _FailingCostEventQueueManager(super.db);

  @override
  Future<int> enqueueCostEvent({
    required int costEventId,
    String? syncId,
  }) async {
    throw StateError('synthetic enqueue failure');
  }
}

/// Holds the queue write open so a test can act while it is in flight.
class _GatedCostEventQueueManager extends SyncQueueManager {
  _GatedCostEventQueueManager(super.db);

  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<int> enqueueCostEvent({
    required int costEventId,
    String? syncId,
  }) async {
    entered.complete();
    await release.future;
    return super.enqueueCostEvent(costEventId: costEventId, syncId: syncId);
  }
}

void main() {
  late AppDatabase db;
  late CostEventRepository repo;

  setUp(() {
    db = createTestDatabase();
    // No sync queue manager needed for tests
    repo = CostEventRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('CostEventRepository', () {
    test('provider disposal cancels a pending coalesced notification', () async {
      final timers = <Timer>[];
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          syncQueueManagerProvider.overrideWithValue(SyncQueueManager(db)),
        ],
      );
      late StreamSubscription<void> subscription;
      addTearDown(() => subscription.cancel());
      runZoned(
        () {
          subscription = container
              .read(costEventRepositoryProvider)
              .watchCommittedChanges()
              .listen((_) {});
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            timers.add(timer);
            return timer;
          },
        ),
      );
      try {
        expect(timers.where((timer) => timer.isActive), hasLength(1));
      } finally {
        container.dispose();
      }
      // Assert synchronously: no elapsed time or timer draining can mask a leak.
      expect(timers.where((timer) => timer.isActive), isEmpty);
      await subscription.cancel();
    });

    test('commit-only subscriptions emit only after a table change', () async {
      final timers = <Timer>[];
      final notified = Completer<void>();
      final subscription = runZoned(
        () => repo.watchCommittedChanges(emitInitial: false).listen((_) {
          if (!notified.isCompleted) notified.complete();
        }),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            timers.add(timer);
            return timer;
          },
        ),
      );
      addTearDown(subscription.cancel);
      expect(timers, isEmpty);
      expect(notified.isCompleted, isFalse);
      await repo.recordCostEvent(
        apiKeyHash: 'key',
        modelId: 'model',
        cost: 1,
        generationId: 'commit-only',
      );
      await notified.future;
      expect(timers, hasLength(1));
    });

    test(
      'change notifications retain one dirty wake while recovery pauses',
      () async {
        final notifications = <void>[];
        final first = Completer<void>();
        final second = Completer<void>();
        final subscription = repo.watchCommittedChanges().listen((_) {
          notifications.add(null);
          if (!first.isCompleted) {
            first.complete();
          } else if (!second.isCompleted) {
            second.complete();
          }
        });
        addTearDown(subscription.cancel);
        await first.future;
        subscription.pause();
        for (var i = 0; i < 5; i++) {
          await repo.insertSyncedEvent(
            syncId: 'wake-$i',
            apiKeyHash: 'key',
            modelId: 'test',
            cost: 1,
            generationId: 'wake-$i',
            createdAt: DateTime.utc(2026),
          );
          await Future<void>.delayed(Duration.zero);
        }
        expect(notifications, hasLength(1));
        subscription.resume();
        await second.future;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(notifications, hasLength(2));
        final events = await repo.findGenerations({
          'wake-1',
          'wake-4',
          'missing',
        });
        expect(
          events.map((event) => event.generationId),
          unorderedEquals(['wake-1', 'wake-4']),
        );
        expect(await repo.findGenerations({}), isEmpty);
      },
    );

    test('concurrent import does not leave a queued echo', () async {
      final local = CostEventRepository(db, SyncQueueManager(db));
      await Future.wait([
        local.recordCostEvent(
          apiKeyHash: 'key',
          modelId: 'model',
          cost: 2,
          generationId: 'same',
        ),
        repo.insertSyncedEvent(
          syncId: 'remote',
          apiKeyHash: 'key',
          modelId: 'model',
          cost: 2,
          generationId: 'same',
          createdAt: DateTime.utc(2026, 9, 1),
        ),
      ]);
      expect(await db.select(db.costEvents).get(), hasLength(1));
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });

    test('an in-flight queue write blocks no reader and leaves no echo '
        'for an import that lands meanwhile', () async {
      final queue = _GatedCostEventQueueManager(db);
      final local = CostEventRepository(db, queue);
      final recording = local.recordCostEvent(
        apiKeyHash: 'key',
        modelId: 'model',
        cost: 2,
        generationId: 'same',
      );
      await queue.entered.future;
      // The import's sweep runs before the queue row exists, so the recorder
      // must drop its own echo. Neither a read nor the import may wait for
      // the queue write: holding the database's write lock across it stalls
      // every other reader and writer of this account, including a closing
      // account switch.
      expect(await db.select(db.costEvents).get(), hasLength(1));
      await repo.insertSyncedEvent(
        syncId: 'remote',
        apiKeyHash: 'key',
        modelId: 'model',
        cost: 2,
        generationId: 'same',
        createdAt: DateTime.utc(2026, 9, 1),
      );
      queue.release.complete();
      expect(await recording, greaterThan(0));
      final events = await db.select(db.costEvents).get();
      expect(events.single.pendingSync, isFalse);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });

    test('two repository instances serialize generation inserts', () async {
      final other = CostEventRepository(db);
      final ids = await Future.wait([
        repo.recordCostEvent(
          apiKeyHash: 'key',
          modelId: 'model',
          cost: 2,
          generationId: 'race',
        ),
        other.recordCostEvent(
          apiKeyHash: 'key',
          modelId: 'model',
          cost: 2,
          generationId: 'race',
        ),
      ]);
      expect(ids.where((id) => id > 0), hasLength(1));
      expect(await db.select(db.costEvents).get(), hasLength(1));
    });

    test('import adopts sync metadata without another bill or echo', () async {
      await repo.recordCostEvent(
        apiKeyHash: 'key',
        modelId: 'model',
        cost: 0,
        generationId: 'zero',
      );
      await repo.insertSyncedEvent(
        syncId: 'remote',
        apiKeyHash: 'key',
        modelId: 'model',
        cost: 0,
        generationId: 'zero',
        createdAt: DateTime.utc(2026, 9, 1),
      );
      final events = await db.select(db.costEvents).get();
      expect(events, hasLength(1));
      expect(events.single.syncId, 'remote');
      expect(events.single.pendingSync, isFalse);
    });

    group('recordCostEvent', () {
      test('returns positive id', () async {
        final id = await repo.recordCostEvent(
          apiKeyHash: 'abc123hash',
          modelId: 'openai/gpt-4o',
          cost: 0.005,
        );

        expect(id, isPositive);
      });

      test('deduplicates by generationId (returns -1)', () async {
        final id1 = await repo.recordCostEvent(
          apiKeyHash: 'abc123hash',
          modelId: 'openai/gpt-4o',
          cost: 0.005,
          generationId: 'gen-duplicate-001',
        );
        expect(id1, isPositive);

        final id2 = await repo.recordCostEvent(
          apiKeyHash: 'abc123hash',
          modelId: 'openai/gpt-4o',
          cost: 0.005,
          generationId: 'gen-duplicate-001',
        );
        expect(id2, -1);
      });

      test('allows same cost without generationId', () async {
        final id1 = await repo.recordCostEvent(
          apiKeyHash: 'abc123hash',
          modelId: 'openai/gpt-4o',
          cost: 0.005,
        );
        final id2 = await repo.recordCostEvent(
          apiKeyHash: 'abc123hash',
          modelId: 'openai/gpt-4o',
          cost: 0.005,
        );

        expect(id1, isPositive);
        expect(id2, isPositive);
        expect(id1, isNot(id2));
      });

      test('returns inserted id when sync enqueue fails', () async {
        final repoWithFailingQueue = CostEventRepository(
          db,
          _FailingCostEventQueueManager(db),
        );

        final id = await repoWithFailingQueue.recordCostEvent(
          apiKeyHash: 'abc123hash',
          modelId: 'openai/gpt-4o',
          cost: 0.005,
          generationId: 'gen-enqueue-failure',
        );

        expect(id, isPositive);
        final event = await (db.select(
          db.costEvents,
        )..where((event) => event.id.equals(id))).getSingle();
        expect(event.generationId, 'gen-enqueue-failure');
        expect(event.pendingSync, isTrue);
      });

      test('synced event deduplicates by generationId', () async {
        final id = await repo.recordCostEvent(
          apiKeyHash: 'abc123hash',
          modelId: 'openai/gpt-4o',
          cost: 0.005,
          generationId: 'gen-synced-duplicate',
        );
        expect(id, isPositive);

        await repo.insertSyncedEvent(
          syncId: 'remote-sync-id',
          apiKeyHash: 'abc123hash',
          modelId: 'openai/gpt-4o',
          cost: 0.005,
          createdAt: DateTime.now(),
          generationId: 'gen-synced-duplicate',
        );

        final events = await db.select(db.costEvents).get();
        expect(events, hasLength(1));
        expect(events.single.generationId, 'gen-synced-duplicate');
      });
    });

    group('getCostInDateRange', () {
      test('uses authoritative cost only', () async {
        final now = DateTime.now();
        final start = now.subtract(const Duration(hours: 1));
        final end = now.add(const Duration(hours: 1));

        await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'openai/gpt-4o',
          cost: 0.01,
          searchCost: 0.002,
          createdAt: now,
        );
        await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'anthropic/claude-3.5-sonnet',
          cost: 0.02,
          searchCost: 0.003,
          createdAt: now,
        );

        final total = await repo.getCostInDateRange(start, end);
        expect(total, closeTo(0.03, 0.0001));
      });

      test('filters by apiKeyHash', () async {
        final now = DateTime.now();
        final start = now.subtract(const Duration(hours: 1));
        final end = now.add(const Duration(hours: 1));

        await repo.recordCostEvent(
          apiKeyHash: 'key_a',
          modelId: 'openai/gpt-4o',
          cost: 0.01,
          createdAt: now,
        );
        await repo.recordCostEvent(
          apiKeyHash: 'key_b',
          modelId: 'openai/gpt-4o',
          cost: 0.05,
          createdAt: now,
        );

        final totalA = await repo.getCostInDateRange(
          start,
          end,
          apiKeyHash: 'key_a',
        );
        expect(totalA, closeTo(0.01, 0.0001));

        final totalB = await repo.getCostInDateRange(
          start,
          end,
          apiKeyHash: 'key_b',
        );
        expect(totalB, closeTo(0.05, 0.0001));
      });

      test('returns 0 for empty date range', () async {
        final farFuture = DateTime(2099, 1, 1);
        final farFutureEnd = DateTime(2099, 1, 2);

        final total = await repo.getCostInDateRange(farFuture, farFutureEnd);
        expect(total, 0.0);
      });
    });

    group('getConversationCost', () {
      test('returns cost for a conversation syncId', () async {
        const convSyncId = 'conv-sync-abc';

        await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'openai/gpt-4o',
          cost: 0.01,
          searchCost: 0.001,
          conversationSyncId: convSyncId,
        );
        await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'openai/gpt-4o',
          cost: 0.02,
          conversationSyncId: convSyncId,
        );
        // Different conversation
        await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'openai/gpt-4o',
          cost: 0.99,
          conversationSyncId: 'other-conv',
        );

        final cost = await repo.getConversationCost(convSyncId);
        expect(cost, closeTo(0.03, 0.0001));
      });

      test('returns 0 for unknown conversation', () async {
        final cost = await repo.getConversationCost('nonexistent-conv');
        expect(cost, 0.0);
      });
    });

    group('getCostByModel', () {
      test('groups by model', () async {
        final now = DateTime.now();
        final start = now.subtract(const Duration(hours: 1));
        final end = now.add(const Duration(hours: 1));

        await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'openai/gpt-4o',
          cost: 0.01,
          searchCost: 0.004,
          promptTokens: 100,
          completionTokens: 50,
          createdAt: now,
        );
        await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'openai/gpt-4o',
          cost: 0.02,
          promptTokens: 200,
          completionTokens: 100,
          createdAt: now,
        );
        await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'anthropic/claude-3.5-sonnet',
          cost: 0.05,
          promptTokens: 300,
          completionTokens: 150,
          createdAt: now,
        );

        final breakdown = await repo.getCostByModel(start, end);

        expect(breakdown, hasLength(2));

        // Ordered by total_cost DESC, so Claude first
        final claude = breakdown.firstWhere(
          (b) => b.modelId.contains('claude'),
        );
        expect(claude.totalCost, closeTo(0.05, 0.0001));
        expect(claude.eventCount, 1);
        expect(claude.totalPromptTokens, 300);
        expect(claude.totalCompletionTokens, 150);

        final gpt = breakdown.firstWhere((b) => b.modelId.contains('gpt'));
        expect(gpt.totalCost, closeTo(0.03, 0.0001));
        expect(gpt.totalSearchCost, closeTo(0.004, 0.0001));
        expect(gpt.eventCount, 2);
        expect(gpt.totalPromptTokens, 300);
        expect(gpt.totalCompletionTokens, 150);
      });
    });

    group('getPendingSyncEvents', () {
      test('returns unsynced events', () async {
        await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'openai/gpt-4o',
          cost: 0.01,
        );
        await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'openai/gpt-4o',
          cost: 0.02,
        );

        final pending = await repo.getPendingSyncEvents();
        expect(pending, hasLength(2));
        expect(pending.every((e) => e.pendingSync), isTrue);
      });

      test('respects limit', () async {
        for (int i = 0; i < 5; i++) {
          await repo.recordCostEvent(
            apiKeyHash: 'key1',
            modelId: 'openai/gpt-4o',
            cost: 0.01 * i,
          );
        }

        final pending = await repo.getPendingSyncEvents(limit: 3);
        expect(pending, hasLength(3));
      });
    });

    group('markSynced', () {
      test('clears pendingSync flag', () async {
        final id1 = await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'openai/gpt-4o',
          cost: 0.01,
        );
        final id2 = await repo.recordCostEvent(
          apiKeyHash: 'key1',
          modelId: 'openai/gpt-4o',
          cost: 0.02,
        );

        // Both should be pending
        var pending = await repo.getPendingSyncEvents();
        expect(pending, hasLength(2));

        // Mark first as synced
        await repo.markSynced([id1]);

        pending = await repo.getPendingSyncEvents();
        expect(pending, hasLength(1));
        expect(pending.first.id, id2);
      });

      test('handles empty list gracefully', () async {
        // Should not throw
        await repo.markSynced([]);

        final pending = await repo.getPendingSyncEvents();
        expect(pending, isEmpty);
      });
    });
  });
}
