// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/test_database.dart';

void main() {
  const userId = 'cost-event-user';

  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late MockSyncEncryptionService encryption;
  late SyncQueueManager queueManager;
  late SyncStateMachine state;

  PushPipeline buildPipeline() => PushPipeline(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: queueManager,
    supabase: adapter,
    state: state,
  );

  setUp(() {
    db = createTestDatabase();
    server = FakeSyncServer.entitled();
    adapter = FakeSupabaseAdapter(
      server.newClient(userId: userId),
      userEmail: '$userId@test.com',
    );
    auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    encryption = MockSyncEncryptionService();
    queueManager = SyncQueueManager(db);
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
  });

  tearDown(() async {
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });

  test(
    'retry after committed cost-event upsert reuses the reserved syncId',
    () async {
      final costEventId = await db
          .into(db.costEvents)
          .insert(
            CostEventsCompanion.insert(
              apiKeyHash: 'key-hash',
              modelId: 'test/model',
              cost: 0.01,
              generationId: const Value('generation-1'),
            ),
          );
      await queueManager.enqueueCostEvent(costEventId: costEventId);

      var simulateCrash = true;
      adapter.afterUpsert = (table) {
        if (table == 'sync_cost_events' && simulateCrash) {
          simulateCrash = false;
          throw StateError('simulated crash after remote commit');
        }
      };

      await buildPipeline().drain();

      final afterCrash = await (db.select(
        db.costEvents,
      )..where((t) => t.id.equals(costEventId))).getSingle();
      final reservedSyncId = afterCrash.syncId;
      expect(reservedSyncId, isNotNull);
      expect(afterCrash.pendingSync, isTrue);
      expect(
        server.findRow(
          userId: userId,
          type: SyncEntityType.costEvent,
          syncId: reservedSyncId!,
        ),
        isNotNull,
      );
      expect(
        server.rowCount(userId: userId, type: SyncEntityType.costEvent),
        1,
      );

      final queued = (await db.select(db.syncQueue).get()).single;
      await (db.update(
        db.syncQueue,
      )..where((t) => t.id.equals(queued.id))).write(
        SyncQueueCompanion(
          lastAttempt: Value(
            DateTime.now().subtract(const Duration(minutes: 1)),
          ),
        ),
      );
      adapter.afterUpsert = null;

      final retry = await buildPipeline().drain();

      expect(retry.success, isTrue, reason: retry.error);
      final afterRetry = await (db.select(
        db.costEvents,
      )..where((t) => t.id.equals(costEventId))).getSingle();
      expect(afterRetry.syncId, reservedSyncId);
      expect(afterRetry.pendingSync, isFalse);
      expect(
        server.rowCount(userId: userId, type: SyncEntityType.costEvent),
        1,
      );
      expect(await db.select(db.syncQueue).get(), isEmpty);
    },
  );
}
