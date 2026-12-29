// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

class _FakeAgentRun extends Fake implements AgentRun {}

class _FakeCiphertextContext extends Fake implements SyncCiphertextContext {}

void main() {
  const userId = 'agent-run-user';

  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late MockSyncEncryptionService encryption;
  late SyncQueueManager queueManager;
  late SyncStateMachine state;
  late AgentRunRepository repository;

  PushPipeline buildPipeline({SyncIdentityGuard? ownershipGuard}) =>
      PushPipeline(
        db: db,
        encryption: encryption,
        auth: auth,
        queueManager: queueManager,
        supabase: adapter,
        state: state,
        ownershipGuard: ownershipGuard,
      );

  setUpAll(() {
    registerFallbackValue(_FakeAgentRun());
    registerFallbackValue(<AgentRunStep>[]);
    registerFallbackValue(_FakeCiphertextContext());
  });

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
    when(
      () => encryption.encryptAgentRun(
        any(),
        any(),
        conversationSyncId: any(named: 'conversationSyncId'),
        assistantMessageSyncId: any(named: 'assistantMessageSyncId'),
        parentRunSyncId: any(named: 'parentRunSyncId'),
        context: any(named: 'context'),
      ),
    ).thenAnswer(
      (_) async => EncryptedSyncData(
        encryptedContent: 'v3:encrypted-agent-run',
        nonce: 'nonce',
      ),
    );
    queueManager = SyncQueueManager(db);
    repository = AgentRunRepository(db, queueManager);
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
  });

  tearDown(() async {
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });

  Future<AgentRun> createTerminalRun({
    int? conversationId,
    int? assistantMessageId,
  }) async {
    final run = await repository.createRun(
      query: 'Agent request',
      title: 'Synced run',
      conversationId: conversationId,
      assistantMessageId: assistantMessageId,
    );
    await db
        .into(db.agentRunSteps)
        .insert(
          AgentRunStepsCompanion.insert(
            runId: run.id,
            stepIndex: 0,
            title: 'Search',
            detail: const Value('Sanitized detail'),
            capability: const Value('web'),
            status: AgentRunStepStatus.completed,
            inputJson: const Value('{"query":"release"}'),
            outputJson: const Value('{"matches":2}'),
          ),
        );
    await repository.markRunTerminalIfActive(
      id: run.id,
      status: AgentRunStatus.completed,
      resultMarkdown: '# Result',
    );
    return repository.getRun(run.id);
  }

  test(
    'successful push maps run, steps, parents, and acknowledges revision',
    () async {
      final conversation = await insertTestConversation(
        db,
        syncId: 'conversation-sync',
      );
      final message = await insertTestMessage(
        db,
        conversationId: conversation.id,
        role: MessageRole.assistant,
        syncId: 'assistant-sync',
      );
      final run = await createTerminalRun(
        conversationId: conversation.id,
        assistantMessageId: message.id,
      );

      final result = await buildPipeline().drain();

      expect(result.success, isTrue, reason: result.error);
      final stored = await repository.getRun(run.id);
      expect(stored.pendingSync, isFalse);
      expect(stored.localRevision, 1);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      final remote = server.findRow(
        userId: userId,
        type: SyncEntityType.agentRun,
        syncId: run.syncId!,
      );
      expect(remote, isNotNull);
      expect(remote!.parentSyncId, 'conversation-sync');
      final captured = verify(
        () => encryption.encryptAgentRun(
          captureAny(),
          captureAny(),
          conversationSyncId: captureAny(named: 'conversationSyncId'),
          assistantMessageSyncId: captureAny(named: 'assistantMessageSyncId'),
          parentRunSyncId: captureAny(named: 'parentRunSyncId'),
          context: any(named: 'context'),
        ),
      ).captured;
      expect((captured[0] as AgentRun).resultMarkdown, '# Result');
      expect(captured[1] as List<AgentRunStep>, hasLength(1));
      expect(captured[2], 'conversation-sync');
      expect(captured[3], 'assistant-sync');
      expect(captured[4], isNull);
    },
  );

  test(
    'account switch after encryption aborts before the remote write',
    () async {
      final run = await createTerminalRun();
      var currentUserId = userId;
      final writes = <String>[];
      adapter.beforeUpsert = (table) => writes.add(table);
      when(
        () => encryption.encryptAgentRun(
          any(),
          any(),
          conversationSyncId: any(named: 'conversationSyncId'),
          assistantMessageSyncId: any(named: 'assistantMessageSyncId'),
          parentRunSyncId: any(named: 'parentRunSyncId'),
          context: any(named: 'context'),
        ),
      ).thenAnswer((_) async {
        currentUserId = 'second-account';
        return EncryptedSyncData(
          encryptedContent: 'v3:encrypted-agent-run',
          nonce: 'nonce',
        );
      });
      final guard = SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated(userId),
        currentSupabaseUserId: () => currentUserId,
      );

      await expectLater(
        buildPipeline(ownershipGuard: guard).drain(),
        throwsA(
          isA<SyncOwnershipException>().having(
            (error) => error.failure,
            'failure',
            SyncOwnershipFailure.identityMismatch,
          ),
        ),
      );

      expect(writes, isEmpty);
      expect(
        server.findRow(
          userId: userId,
          type: SyncEntityType.agentRun,
          syncId: run.syncId!,
        ),
        isNull,
      );
      expect(
        server.findRow(
          userId: 'second-account',
          type: SyncEntityType.agentRun,
          syncId: run.syncId!,
        ),
        isNull,
      );
    },
  );

  test('defers while an existing parent conversation has no sync id', () async {
    final conversation = await insertTestConversation(db);
    final run = await createTerminalRun(conversationId: conversation.id);

    final result = await buildPipeline().drain();

    expect(result.success, isTrue, reason: result.error);
    expect(
      server.findRow(
        userId: userId,
        type: SyncEntityType.agentRun,
        syncId: run.syncId!,
      ),
      isNull,
    );
    final queued = await db.select(db.syncQueue).get();
    expect(
      queued.map((item) => item.entityType),
      containsAll(['conversation', 'agent_run']),
    );
    verifyNever(
      () => encryption.encryptAgentRun(
        any(),
        any(),
        conversationSyncId: any(named: 'conversationSyncId'),
        assistantMessageSyncId: any(named: 'assistantMessageSyncId'),
        parentRunSyncId: any(named: 'parentRunSyncId'),
        context: any(named: 'context'),
      ),
    );
  });

  test('tombstone push acknowledges without purging the local run', () async {
    final run = await createTerminalRun();
    expect((await buildPipeline().drain()).success, isTrue);

    await (db.update(
      db.agentRuns,
    )..where((row) => row.id.equals(run.id))).write(
      const AgentRunsCompanion(
        isDeleted: Value(true),
        pendingSync: Value(true),
        localRevision: Value(2),
      ),
    );
    await queueManager.enqueueAgentRun(
      runId: run.id,
      syncId: run.syncId!,
      operation: SyncOperation.delete,
    );

    final result = await buildPipeline().drain();

    expect(result.success, isTrue, reason: result.error);
    final local = await repository.getRun(run.id);
    expect(local.isDeleted, isTrue);
    expect(local.pendingSync, isFalse);
    expect(local.localRevision, 2);
    expect(
      server
          .findRow(
            userId: userId,
            type: SyncEntityType.agentRun,
            syncId: run.syncId!,
          )!
          .isDeleted,
      isTrue,
    );
  });
}
