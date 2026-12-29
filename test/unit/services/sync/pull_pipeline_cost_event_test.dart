// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/settings/data/repositories/cost_event_repository.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late FakeSupabaseAdapter adapter;
  late SyncStateMachine state;
  late CursorManager cursors;
  late PullPipeline pipeline;
  late CostEventRepository repository;
  final createdAt = DateTime.utc(2026, 8, 1);

  setUp(() {
    db = createTestDatabase();
    repository = CostEventRepository(db);
    final server = FakeSyncServer.entitled();
    adapter = FakeSupabaseAdapter(server.newClient(userId: 'cost-user'));
    adapter.beforeSyncChangeHorizon = () async {
      throw FakeRpcUnavailableException('horizon unavailable');
    };
    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn('cost-user');
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
    cursors = CursorManager(db);
    pipeline = PullPipeline(
      db: db,
      encryption: MockSyncEncryptionService(),
      auth: auth,
      queueManager: SyncQueueManager(db),
      supabase: adapter,
      cursors: cursors,
      state: state,
    );
  });

  tearDown(() async {
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });

  Future<void> seed(String syncId, Object? cost) async {
    await adapter.from('sync_cost_events').upsert({
      'user_id': 'cost-user',
      'sync_id': syncId,
      'api_key_hash': 'key',
      'model_id': 'model',
      'cost': cost,
      'generation_id': 'gen',
      'event_created_at': createdAt.toIso8601String(),
    });
  }

  for (final importFirst in [true, false]) {
    test(
      'import first=$importFirst converges on one historical generation',
      () async {
        Future<int> record() => repository.recordCostEvent(
          apiKeyHash: 'key',
          modelId: 'model',
          cost: 2,
          generationId: 'gen',
          createdAt: createdAt,
        );
        if (!importFirst) await record();
        await seed('remote-one', 2);
        final result = await pipeline.apply();
        expect(result.quarantined, isEmpty);
        if (importFirst) expect(await record(), -1);
        await seed('remote-two', 2);
        await pipeline.apply();
        final rows = await db.select(db.costEvents).get();
        expect(rows, hasLength(1));
        expect(rows.single.cost, 2);
        expect(rows.single.createdAt.toUtc(), createdAt);
        expect(rows.single.pendingSync, isFalse);
        expect(
          await repository.getCostInDateRange(
            DateTime.utc(2026, 9, 1),
            DateTime.utc(2026, 10, 1),
          ),
          0,
        );
      },
    );
  }

  test('explicit zero imports as a committed event', () async {
    await seed('zero', 0);
    final result = await pipeline.apply();
    expect(result.quarantined, isEmpty);
    final row = await repository.findGeneration('gen');
    expect(row, isNotNull);
    expect(row!.cost, 0);
  });

  for (final cost in [null, -1, 'invalid']) {
    test('malformed cost $cost is quarantined and holds the cursor', () async {
      await seed('bad', cost);
      final before = await cursors.getLastSync('cost_event');
      final result = await pipeline.apply();
      expect(result.quarantined, hasLength(1));
      expect(result.quarantined.single.entityType, 'cost_event');
      expect(await repository.findGeneration('gen'), isNull);
      expect(await cursors.getLastSync('cost_event'), before);
    });
  }
}
