// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_log.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/test_database.dart';

void main() {
  const userId = 'bounded-pipeline-user';
  const timeouts = SyncTimeouts(
    read: Duration(milliseconds: 5),
    write: Duration(milliseconds: 5),
  );

  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late MockSyncEncryptionService encryption;
  late SyncQueueManager queueManager;
  late SyncStateMachine state;
  late CursorManager cursors;
  late List<String> logLines;

  PushPipeline buildPushPipeline() => PushPipeline(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: queueManager,
    supabase: adapter,
    state: state,
    timeouts: timeouts,
  );

  PullPipeline buildPullPipeline() => PullPipeline(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: queueManager,
    supabase: adapter,
    cursors: cursors,
    state: state,
    timeouts: timeouts,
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
    cursors = CursorManager(db);
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });

  test('one push run emits one valid run reference across events', () async {
    final costEventId = await db
        .into(db.costEvents)
        .insert(
          CostEventsCompanion.insert(
            apiKeyHash: 'run-ref-test-key-hash',
            modelId: 'test/model',
            cost: 0.01,
            generationId: const Value('run-ref-generation'),
          ),
        );
    await queueManager.enqueueCostEvent(costEventId: costEventId);
    final runId = SyncLog.newRunId();

    final result = await buildPushPipeline().drain(runId: runId);

    expect(result.success, isTrue);
    expect(result.pushedCount, 1);
    final runRefs = <String>[
      for (final line in logLines)
        if (RegExp(r'\brunRef=([^ ]+)').firstMatch(line) case final match?)
          match.group(1)!,
    ];
    expect(runRefs, hasLength(greaterThanOrEqualTo(3)));
    expect(runRefs, everyElement(isNot('malformed')));
    expect(runRefs.toSet(), hasLength(1));
  });

  test(
    'timed-out push keeps an ambiguously committed write queued without retry charge',
    () async {
      final costEventId = await db
          .into(db.costEvents)
          .insert(
            CostEventsCompanion.insert(
              apiKeyHash: 'bounded-test-key-hash',
              modelId: 'test/model',
              cost: 0.01,
              generationId: const Value('bounded-generation'),
            ),
          );
      await queueManager.enqueueCostEvent(costEventId: costEventId);
      final before = (await db.select(db.syncQueue).get()).single;
      final neverReturns = Completer<void>();
      adapter.afterUpsert = (table) {
        if (table == 'sync_cost_events') return neverReturns.future;
      };

      final result = await buildPushPipeline().drain();

      final queued = (await db.select(db.syncQueue).get()).single;
      final local = await (db.select(
        db.costEvents,
      )..where((row) => row.id.equals(costEventId))).getSingle();
      expect(queued.id, before.id);
      expect(queued.retryCount, before.retryCount);
      expect(result.pushedCount, 0);
      expect(local.pendingSync, isTrue);
      expect(local.syncId, isNotNull);
      expect(
        server.rowCount(userId: userId, type: SyncEntityType.costEvent),
        1,
        reason: 'the fake stalls after the remote commit',
      );
      final timeoutLines = logLines
          .where((line) => line.contains(LogEvents.syncPushTimedOut.id))
          .toList();
      expect(timeoutLines, hasLength(1));
      expect(timeoutLines.single, contains('entityType=cost_event'));
      expect(timeoutLines.single, contains('operation=create'));
      expect(timeoutLines.single, contains('budget=5'));
    },
    timeout: const Timeout(Duration(seconds: 2)),
  );

  test(
    'timed-out pull page returns failure without changing the entity cursor',
    () async {
      final initialTimestamp = DateTime.utc(2026, 7, 28, 10, 30);
      await cursors.setLastSync('folder', initialTimestamp);
      final before = await cursors.getCursor('folder');
      adapter.beforeSyncChangeHorizon = () async {
        throw FakeRpcUnavailableException('v2 unavailable');
      };
      final neverReturns = Completer<void>();
      adapter.beforeSelect = (table) {
        if (table == 'sync_folders') return neverReturns.future;
      };

      final result = await buildPullPipeline().apply();
      final after = await cursors.getCursor('folder');

      expect(result.success, isFalse);
      expect(after, before);
      expect(after.version, before.version);
      expect(after.legacyUpdatedAt, before.legacyUpdatedAt);
      expect(after.changeSeq, before.changeSeq);
    },
    timeout: const Timeout(Duration(seconds: 2)),
  );

  test(
    'timed-out horizon negotiation cannot fall back to v1 and advance a cursor',
    () async {
      final initialTimestamp = DateTime.utc(2026, 7, 28, 11);
      await cursors.setLastSync('folder', initialTimestamp);
      final before = await cursors.getCursor('folder');
      final neverReturns = Completer<void>();
      adapter.beforeSyncChangeHorizon = () => neverReturns.future;

      final result = await buildPullPipeline().apply();
      final after = await cursors.getCursor('folder');

      expect(result.success, isFalse);
      expect(after, before);
      expect(adapter.requestedTables, isEmpty);
      final timeoutLines = logLines
          .where((line) => line.contains(LogEvents.syncPullTimedOut.id))
          .toList();
      expect(timeoutLines, hasLength(1));
      expect(timeoutLines.single, contains('operation=negotiate_v2_horizon'));
    },
    timeout: const Timeout(Duration(seconds: 2)),
  );
}
