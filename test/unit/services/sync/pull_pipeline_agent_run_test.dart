// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

void main() {
  const userId = 'agent-run-pull-user';
  final payloads = <String, Map<String, dynamic>>{};

  setUpAll(() {
    registerFallbackValue(
      EncryptedSyncData(encryptedContent: 'fallback', nonce: 'fallback'),
    );
    registerFallbackValue(
      SyncCiphertextContext(
        ownerUserId: userId,
        recordType: 'sync_agent_runs',
        recordId: 'fallback',
        revision: 1,
      ),
    );
  });

  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSyncServerClient serverClient;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late MockSyncEncryptionService encryption;
  late SyncQueueManager queueManager;
  late SyncStateMachine state;
  late CursorManager cursors;

  PullPipeline buildPipeline({SyncIdentityGuard? ownershipGuard}) =>
      PullPipeline(
        db: db,
        encryption: encryption,
        auth: auth,
        queueManager: queueManager,
        supabase: adapter,
        cursors: cursors,
        state: state,
        ownershipGuard: ownershipGuard,
      );

  Map<String, dynamic> stepPayload({
    int index = 0,
    String title = 'Remote step',
    String outputJson = '{"matches":2}',
  }) {
    final now = DateTime.utc(2026, 7, 27, 12);
    return {
      'step_index': index,
      'title': title,
      'detail': 'Sanitized detail',
      'capability': 'web',
      'status': 'completed',
      'input_json': '{"query":"release"}',
      'output_json': outputJson,
      'error_message': null,
      'started_at': now.toIso8601String(),
      'completed_at': now.add(const Duration(seconds: 1)).toIso8601String(),
    };
  }

  Map<String, dynamic> runPayload({
    String title = 'Remote run',
    String? parentRunSyncId,
    String? assistantMessageSyncId,
    List<Map<String, dynamic>>? steps,
  }) {
    final now = DateTime.utc(2026, 7, 27, 12);
    return {
      'title': title,
      'query': 'Remote agent request',
      'run_type': 'research',
      'status': 'completed',
      'result_markdown': '# Remote result',
      'error_message': null,
      'metadata': '{"remote":true}',
      'created_at': now.toIso8601String(),
      'updated_at': now.add(const Duration(minutes: 1)).toIso8601String(),
      'completed_at': now.add(const Duration(minutes: 1)).toIso8601String(),
      'parent_run_sync_id': parentRunSyncId,
      'conversation_sync_id': null,
      'assistant_message_sync_id': assistantMessageSyncId,
      'steps': steps ?? [stepPayload()],
    };
  }

  Future<void> seedRun(
    String syncId,
    Map<String, dynamic> payload, {
    String? conversationSyncId,
    bool isDeleted = false,
    int revision = 1,
  }) async {
    final cipher = 'cipher-$syncId-$revision';
    payloads[cipher] = payload;
    await serverClient.push(
      type: SyncEntityType.agentRun,
      batch: [
        EncryptedRow(
          syncId: syncId,
          encryptedContent: cipher,
          nonce: 'nonce-$syncId',
          parentSyncId: conversationSyncId,
          isDeleted: isDeleted,
          revision: revision,
          baseRevision: revision == 1 ? null : revision - 1,
        ),
      ],
    );
  }

  setUp(() {
    payloads.clear();
    db = createTestDatabase();
    server = FakeSyncServer.entitled();
    serverClient = server.newClient(userId: userId);
    adapter = FakeSupabaseAdapter(serverClient, userEmail: '$userId@test.com');
    adapter.beforeSyncChangeHorizon = () async {
      throw FakeRpcUnavailableException('get_sync_change_horizon missing');
    };
    auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    encryption = MockSyncEncryptionService();
    when(
      () => encryption.decryptAgentRun(any(), context: any(named: 'context')),
    ).thenAnswer((invocation) async {
      final encrypted =
          invocation.positionalArguments.first as EncryptedSyncData;
      return payloads[encrypted.encryptedContent] ??
          fail('Unexpected ciphertext ${encrypted.encryptedContent}');
    });
    queueManager = SyncQueueManager(db);
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
    cursors = CursorManager(db);
  });

  tearDown(() async {
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });

  test(
    'cursor fallback logs a type and stable code without exception text',
    () async {
      final previousSettings = AppLogger.instance.settings;
      AppLogger.instance.updateSettings(
        const LogSettings(troubleshootingEnabled: true),
      );
      addTearDown(() => AppLogger.instance.updateSettings(previousSettings));
      const sentinel = 'private conversation lower_snake_case';
      adapter.beforeSyncChangeHorizon = () async => throw StateError(sentinel);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await buildPipeline().apply();

      final trace = lines.singleWhere(
        (line) => line.contains('event=sync.cursor_protocol.trace'),
      );
      expect(trace, contains('errorType=StateError'));
      expect(trace, contains('errorCode='));
      expect(trace, isNot(contains(sentinel)));
      expect(trace, isNot(contains('Error:')));
    },
  );

  test(
    'create materializes run and ordered steps without touching FTS',
    () async {
      await seedRun(
        'run-create',
        runPayload(
          steps: [
            stepPayload(index: 1, title: 'Second'),
            stepPayload(index: 0, title: 'First'),
          ],
        ),
      );

      final result = await buildPipeline().apply();

      expect(result.success, isTrue, reason: result.error);
      final run = (await db.select(db.agentRuns).get()).single;
      expect(run.syncId, 'run-create');
      expect(run.pendingSync, isFalse);
      expect(run.localRevision, 1);
      final steps =
          await (db.select(db.agentRunSteps)
                ..where((step) => step.runId.equals(run.id))
                ..orderBy([(step) => OrderingTerm.asc(step.stepIndex)]))
              .get();
      expect(steps.map((step) => step.title), ['First', 'Second']);
      expect(
        (await db
                .customSelect('SELECT count(*) AS count FROM messages_fts')
                .getSingle())
            .read<int>('count'),
        0,
      );
    },
  );

  test('account switch after decryption aborts before local apply', () async {
    await seedRun('run-switch', runPayload());
    var currentUserId = userId;
    final writes = <String>[];
    adapter.beforeUpsert = (table) => writes.add(table);
    when(
      () => encryption.decryptAgentRun(any(), context: any(named: 'context')),
    ).thenAnswer((_) async {
      currentUserId = 'second-account';
      return runPayload();
    });
    final guard = SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated(userId),
      currentSupabaseUserId: () => currentUserId,
    );

    await expectLater(
      buildPipeline(ownershipGuard: guard).apply(),
      throwsA(
        isA<SyncOwnershipException>().having(
          (error) => error.failure,
          'failure',
          SyncOwnershipFailure.identityMismatch,
        ),
      ),
    );

    expect(writes, isEmpty);
    expect(await db.select(db.agentRuns).get(), isEmpty);
    expect(await db.select(db.agentRunSteps).get(), isEmpty);
  });

  test('local pending run wins and remote update is skipped', () async {
    final localId = await db
        .into(db.agentRuns)
        .insert(
          AgentRunsCompanion.insert(
            title: 'Local winner',
            query: 'Local request',
            status: AgentRunStatus.completed,
            syncId: const Value('run-pending'),
            localRevision: const Value(2),
            pendingSync: const Value(true),
          ),
        );
    await seedRun('run-pending', runPayload(title: 'Remote loser'));

    final result = await buildPipeline().apply();

    expect(result.success, isTrue, reason: result.error);
    final local = await (db.select(
      db.agentRuns,
    )..where((run) => run.id.equals(localId))).getSingle();
    expect(local.title, 'Local winner');
    expect(local.pendingSync, isTrue);
    expect(local.localRevision, 2);
  });

  test(
    'attempted create adopts revision 2 and preserves a rebased update',
    () async {
      final payload = runPayload(title: 'Recovered terminal run');
      await seedRun('run-attempted-create', payload);
      expect((await buildPipeline().apply()).success, isTrue);
      final local = (await db.select(db.agentRuns).get()).single;
      await (db.update(db.agentRuns)..where((run) => run.id.equals(local.id)))
          .write(const AgentRunsCompanion(pendingSync: Value(true)));
      await insertTestSyncQueueItem(
        db,
        entityType: 'agent_run',
        entityId: local.id,
        syncId: local.syncId,
        operation: SyncOperation.create,
        lastAttempt: DateTime.now().subtract(const Duration(hours: 1)),
        hasAttemptedWrite: true,
      );
      await seedRun('run-attempted-create', payload, revision: 2);

      final result = await buildPipeline().apply();

      expect(result.success, isTrue, reason: result.error);
      final reconciled = await (db.select(
        db.agentRuns,
      )..where((run) => run.id.equals(local.id))).getSingle();
      expect(reconciled.title, 'Recovered terminal run');
      expect(reconciled.localRevision, 2);
      expect(reconciled.pendingSync, isFalse);
      final queued = (await db.select(db.syncQueue).get()).single;
      expect(queued.operation, SyncOperation.update);
      expect(queued.baseRevision, 2);
      expect(queued.hasAttemptedWrite, isFalse);
      expect(
        (await queueManager.getPendingOperations())
            .where((item) => item.entityId == local.id)
            .map((item) => item.operation),
        isNot(contains(SyncOperation.create)),
      );
    },
  );

  test(
    'equal revision without an attempted write preserves the local run',
    () async {
      await seedRun('run-device-wins', runPayload(title: 'Remote original'));
      expect((await buildPipeline().apply()).success, isTrue);
      final local = (await db.select(db.agentRuns).get()).single;
      await seedRun(
        'run-device-wins',
        runPayload(title: 'Remote concurrent'),
        revision: 2,
      );
      await (db.update(
        db.agentRuns,
      )..where((run) => run.id.equals(local.id))).write(
        const AgentRunsCompanion(
          title: Value('Local winner'),
          localRevision: Value(2),
          pendingSync: Value(true),
        ),
      );
      await insertTestSyncQueueItem(
        db,
        entityType: 'agent_run',
        entityId: local.id,
        syncId: local.syncId,
        operation: SyncOperation.create,
      );

      final result = await buildPipeline().apply();

      expect(result.success, isTrue, reason: result.error);
      final preserved = await (db.select(
        db.agentRuns,
      )..where((run) => run.id.equals(local.id))).getSingle();
      expect(preserved.title, 'Local winner');
      expect(preserved.localRevision, 2);
      expect(preserved.pendingSync, isTrue);
      final queued = (await db.select(db.syncQueue).get()).single;
      expect(queued.operation, SyncOperation.create);
      expect(queued.hasAttemptedWrite, isFalse);
    },
  );

  test('remote tombstone marks a non-pending local run deleted', () async {
    await seedRun('run-delete', runPayload());
    expect((await buildPipeline().apply()).success, isTrue);
    await seedRun('run-delete', runPayload(), isDeleted: true, revision: 2);

    final result = await buildPipeline().apply();

    expect(result.success, isTrue, reason: result.error);
    final local = (await db.select(db.agentRuns).get()).single;
    expect(local.isDeleted, isTrue);
    expect(local.pendingSync, isFalse);
    expect(local.localRevision, 2);
  });

  test('remote tombstone rebases an attempted create as a delete', () async {
    final payload = runPayload(title: 'Remote tombstone recovery');
    await seedRun('run-attempted-delete', payload);
    expect((await buildPipeline().apply()).success, isTrue);
    final local = (await db.select(db.agentRuns).get()).single;
    await (db.update(db.agentRuns)..where((run) => run.id.equals(local.id)))
        .write(const AgentRunsCompanion(pendingSync: Value(true)));
    await insertTestSyncQueueItem(
      db,
      entityType: 'agent_run',
      entityId: local.id,
      syncId: local.syncId,
      operation: SyncOperation.create,
      lastAttempt: DateTime.now().subtract(const Duration(hours: 1)),
      hasAttemptedWrite: true,
    );
    await seedRun(
      'run-attempted-delete',
      payload,
      isDeleted: true,
      revision: 2,
    );

    final result = await buildPipeline().apply();

    expect(result.success, isTrue, reason: result.error);
    final reconciled = await (db.select(
      db.agentRuns,
    )..where((run) => run.id.equals(local.id))).getSingle();
    expect(reconciled.isDeleted, isTrue);
    expect(reconciled.pendingSync, isFalse);
    expect(reconciled.localRevision, 2);
    final queued = (await db.select(db.syncQueue).get()).single;
    expect(queued.operation, SyncOperation.delete);
    expect(queued.baseRevision, 2);
    expect(queued.hasAttemptedWrite, isFalse);
  });

  test(
    'tombstoned conversation skips the run and advances its cursor',
    () async {
      await insertTestConversation(
        db,
        syncId: 'deleted-conversation',
        isDeleted: true,
      );
      await seedRun(
        'run-deleted-chat',
        runPayload(),
        conversationSyncId: 'deleted-conversation',
      );

      final result = await buildPipeline().apply();

      expect(result.success, isTrue);
      expect(result.quarantined, isEmpty);
      expect(result.pulledCount, 1);
      expect(await db.select(db.agentRuns).get(), isEmpty);
      final remote = (await serverClient.pull(
        type: SyncEntityType.agentRun,
      )).rows.single;
      expect(
        (await cursors.getLastSync('agent_run'))!.millisecondsSinceEpoch ~/
            1000,
        remote.serverUpdatedAt.millisecondsSinceEpoch ~/ 1000,
      );
    },
  );

  test(
    'old remote tombstoned parent skips without changing the server run',
    () async {
      await serverClient.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: 'old-deleted-parent',
            encryptedContent: 'cipher',
            nonce: 'nonce',
          ),
        ],
      );
      server.forceLegacyTombstoneWithoutCascade(
        userId: userId,
        type: SyncEntityType.conversation,
        syncId: 'old-deleted-parent',
      );
      await cursors.setLastSync('conversation', DateTime.utc(2099));
      await seedRun(
        'run-old-deleted-parent',
        runPayload(),
        conversationSyncId: 'old-deleted-parent',
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await buildPipeline().apply();
      expect(result.quarantined, isEmpty);
      expect(await db.select(db.agentRuns).get(), isEmpty);
      expect(
        logs.any(
          (line) =>
              line.contains('entityType=agent_run') &&
              line.contains('reason=parent_tombstoned'),
        ),
        isTrue,
      );
      expect(
        (await serverClient.pull(
          type: SyncEntityType.agentRun,
        )).rows.single.isDeleted,
        isFalse,
      );
      expect(await cursors.getLastSync('agent_run'), isNotNull);
    },
  );

  test(
    'missing conversation skips the run like a missing message parent',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await seedRun(
        'run-orphan',
        runPayload(),
        conversationSyncId: 'missing-conversation',
      );

      final result = await buildPipeline().apply();

      expect(result.success, isTrue);
      expect(result.quarantined, isEmpty);
      expect(result.pulledCount, 1);
      expect(await db.select(db.agentRuns).get(), isEmpty);
      expect(
        logs.where(
          (line) => line.contains('event=sync.parent_resolution.degraded'),
        ),
        contains(
          allOf(contains('agent_run'), contains('parent_absent_remote')),
        ),
        reason: 'A dropped run must remain visible in default warning logs.',
      );
      final remote = (await serverClient.pull(
        type: SyncEntityType.agentRun,
      )).rows.single;
      expect(
        (await cursors.getLastSync('agent_run'))!.millisecondsSinceEpoch ~/
            1000,
        remote.serverUpdatedAt.millisecondsSinceEpoch ~/ 1000,
      );
    },
  );

  for (final interrupted in [false, true]) {
    test(
      'bootstrap relinks across metadata pages; interrupted=$interrupted',
      () async {
        adapter.beforeSyncChangeHorizon = null;
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await seedRun(
          'child',
          runPayload(parentRunSyncId: 'parent', steps: []),
        );
        for (var i = 0; i < 499; i++) {
          await seedRun('filler-$i', runPayload(steps: []));
        }
        await seedRun('parent', {
          ...runPayload(steps: []),
          if (interrupted) 'title': 42,
        });
        final first = await buildPipeline().apply();
        if (interrupted) {
          expect(first.quarantined, isNotEmpty);
          expect((await cursors.getCursor('agent_run')).isNone, isTrue);
          payloads['cipher-parent-1'] = runPayload(
            title: 'Repaired',
            steps: [],
          );
          final retry = await buildPipeline().apply();
          expect(retry.quarantined, isEmpty);
        } else {
          expect(first.quarantined, isEmpty);
        }
        final rows = await db.select(db.agentRuns).get();
        final child = rows.singleWhere((row) => row.syncId == 'child');
        final parent = rows.singleWhere((row) => row.syncId == 'parent');
        expect(child.parentRunId, parent.id);
        expect(lines.join(), contains('reason=parent_linked'));
        expect((await cursors.getCursor('agent_run')).isV2, isTrue);
        expect(
          adapter.bootstrapInventorySelectCount('sync_agent_runs'),
          greaterThanOrEqualTo(3),
        );
      },
    );
  }

  test('child pulled before parent is relinked at batch end', () async {
    await seedRun('run-child', runPayload(parentRunSyncId: 'run-parent'));
    await seedRun('run-parent', runPayload(title: 'Parent'));

    final result = await buildPipeline().apply();

    expect(result.success, isTrue, reason: result.error);
    final runs = await db.select(db.agentRuns).get();
    final child = runs.singleWhere((run) => run.syncId == 'run-child');
    final parent = runs.singleWhere((run) => run.syncId == 'run-parent');
    expect(child.parentRunId, parent.id);
  });

  for (final deleted in [false, true]) {
    test('v2 orphan run advances its cursor (tombstoned=$deleted)', () async {
      adapter.beforeSyncChangeHorizon = null;
      if (deleted) {
        await insertTestConversation(db, syncId: 'gone-chat', isDeleted: true);
      }
      await seedRun('v2-orphan', runPayload(), conversationSyncId: 'gone-chat');

      final result = await buildPipeline().apply();

      expect(result.success, isTrue, reason: result.error);
      expect(result.quarantined, isEmpty);
      expect(result.pulledCount, 1);
      expect(await db.select(db.agentRuns).get(), isEmpty);
      final cursor = await cursors.getCursor('agent_run');
      expect(cursor.isV2, isTrue);
      expect(cursor.changeSeq, BigInt.one);
    });
  }

  test(
    'quarantined conversation holds its run until the parent is repaired',
    () async {
      await serverClient.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: 'broken-conversation',
            encryptedContent: 'broken-chat-cipher',
            nonce: 'broken-chat-nonce',
          ),
        ],
      );
      var broken = true;
      when(
        () => encryption.decryptConversation(
          any(),
          context: any(named: 'context'),
        ),
      ).thenAnswer(
        (_) async => {
          'title': 'Parent chat',
          'agent_settings': broken ? 42 : null,
        },
      );
      await seedRun(
        'held-run',
        runPayload(),
        conversationSyncId: 'broken-conversation',
      );

      final held = await buildPipeline().apply();

      expect(held.quarantined.map((row) => row.entityType).toSet(), {
        'conversation',
        'agent_run',
      });
      expect(held.quarantined.last.step, 'parent-quarantined');
      expect(held.pulledCount, 0);
      expect(await db.select(db.agentRuns).get(), isEmpty);
      expect(await cursors.getLastSync('agent_run'), isNull);

      broken = false;
      final recovered = await buildPipeline().apply();
      expect(recovered.quarantined, isEmpty);
      final run = await db.select(db.agentRuns).getSingle();
      final conversation = await db.select(db.conversations).getSingle();
      expect(run.conversationId, conversation.id);
      expect(await cursors.getLastSync('agent_run'), isNotNull);
    },
  );

  test(
    'absent parent run leaves an optional link and never holds the cursor',
    () async {
      await seedRun(
        'child-without-parent',
        runPayload(parentRunSyncId: 'missing-run'),
      );

      final result = await buildPipeline().apply();

      expect(result.quarantined, isEmpty);
      expect(result.pulledCount, 1);
      expect((await db.select(db.agentRuns).getSingle()).parentRunId, isNull);
      final remote = (await serverClient.pull(
        type: SyncEntityType.agentRun,
      )).rows.single;
      expect(
        (await cursors.getLastSync('agent_run'))!.millisecondsSinceEpoch ~/
            1000,
        remote.serverUpdatedAt.millisecondsSinceEpoch ~/ 1000,
      );
    },
  );

  test('re-pull replaces embedded steps instead of duplicating them', () async {
    await seedRun('run-replace', runPayload());
    expect((await buildPipeline().apply()).success, isTrue);
    await seedRun(
      'run-replace',
      runPayload(
        title: 'Updated',
        steps: [stepPayload(title: 'Replacement', outputJson: '{"matches":5}')],
      ),
      revision: 2,
    );

    final result = await buildPipeline().apply();

    expect(result.success, isTrue, reason: result.error);
    final run = (await db.select(db.agentRuns).get()).single;
    final steps = await (db.select(
      db.agentRunSteps,
    )..where((step) => step.runId.equals(run.id))).get();
    expect(steps, hasLength(1));
    expect(steps.single.title, 'Replacement');
    expect(steps.single.outputJson, '{"matches":5}');
    expect(run.title, 'Updated');
    expect(run.localRevision, 2);
  });
}
