// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';
import 'package:unboundchat/services/sync/sync_pipeline/pull_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

/// Rows that never reached the cloud although nothing marks them as waiting:
/// no sync id and `pending_sync = 0`, as a Guest import leaves them.
void main() {
  const userId = 'unsent-rows-user';

  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late SyncEncryptionService encryption;
  late SyncQueueManager queueManager;
  late SyncStateMachine state;

  setUp(() async {
    db = createTestDatabase();
    server = FakeSyncServer.entitled();
    adapter = FakeSupabaseAdapter(
      server.newClient(userId: userId),
      userEmail: '$userId@test.com',
    );
    auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    encryption = await initTestEncryption();
    queueManager = SyncQueueManager(db);
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
  });

  tearDown(() async {
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });

  Future<SyncResult> drain() => PushPipeline(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: queueManager,
    supabase: adapter,
    state: state,
  ).drain();

  Future<void> ageQueueAttempts() => db
      .update(db.syncQueue)
      .write(
        SyncQueueCompanion(
          lastAttempt: Value(DateTime.now().subtract(const Duration(hours: 1))),
        ),
      );

  int cloudRows(SyncEntityType type) =>
      server.rowCount(userId: userId, type: type);

  Future<int> insertMemory(
    String uuid, {
    AgentMemoryType type = AgentMemoryType.memory,
    int? conversationId,
    int? projectId,
    String? syncId,
    AgentMemoryStatus status = AgentMemoryStatus.active,
    bool pendingSync = false,
  }) => db
      .into(db.agentMemories)
      .insert(
        AgentMemoriesCompanion.insert(
          memoryUuid: uuid,
          type: type,
          title: 'Memory',
          summary: 'Summary',
          scope: conversationId != null
              ? AgentMemoryScope.conversation
              : projectId != null
              ? AgentMemoryScope.project
              : AgentMemoryScope.global,
          conversationId: Value(conversationId),
          projectId: Value(projectId),
          syncId: Value(syncId),
          status: Value(status),
          pendingSync: Value(pendingSync),
        ),
      );

  Future<int> insertRun(
    int conversationId, {
    AgentRunStatus status = AgentRunStatus.completed,
  }) => db
      .into(db.agentRuns)
      .insert(
        AgentRunsCompanion.insert(
          conversationId: Value(conversationId),
          title: 'Run',
          query: 'Query',
          status: status,
        ),
      );

  Future<({Folder folder, Conversation chat, Message message})>
  insertUnsentChat() async {
    final folder = await insertTestFolder(db);
    final chat = await insertTestConversation(db, folderId: folder.id);
    final message = await insertTestMessage(db, conversationId: chat.id);
    for (final (syncId, pendingSync) in [
      (folder.syncId, folder.pendingSync),
      (chat.syncId, chat.pendingSync),
      (message.syncId, message.pendingSync),
    ]) {
      expect(syncId, isNull);
      expect(pendingSync, isFalse);
    }
    return (folder: folder, chat: chat, message: message);
  }

  test('initial sync marks unsent rows as waiting and sends them', () async {
    await insertUnsentChat();

    expect(await queueManager.enqueueAllForInitialSync(), 3);
    expect((await db.select(db.folders).get()).single.pendingSync, isTrue);
    expect(
      (await db.select(db.conversations).get()).single.pendingSync,
      isTrue,
    );
    expect((await db.select(db.messages).get()).single.pendingSync, isTrue);

    final result = await drain();

    expect(result.success, isTrue, reason: result.error);
    expect(cloudRows(SyncEntityType.folder), 1);
    expect(cloudRows(SyncEntityType.conversation), 1);
    expect(cloudRows(SyncEntityType.message), 1);
    expect(await db.select(db.syncQueue).get(), isEmpty);
    expect((await db.select(db.folders).get()).single.pendingSync, isFalse);
    expect(
      (await db.select(db.conversations).get()).single.pendingSync,
      isFalse,
    );
    expect((await db.select(db.messages).get()).single.pendingSync, isFalse);
  });

  test('a queue row alone never uploads a row that does not wait', () async {
    final rows = await insertUnsentChat();
    final toolData = await insertTestToolData(db, conversationId: rows.chat.id);
    final memoryId = await insertMemory('unsent', conversationId: rows.chat.id);
    final runId = await insertRun(rows.chat.id);
    for (final (entityType, entityId) in [
      ('folder', rows.folder.id),
      ('conversation', rows.chat.id),
      ('message', rows.message.id),
      ('tool_data', toolData.id),
      ('agent_memory', memoryId),
      ('agent_run', runId),
    ]) {
      await insertTestSyncQueueItem(
        db,
        entityType: entityType,
        entityId: entityId,
      );
    }

    final result = await drain();

    expect(result.success, isTrue, reason: result.error);
    for (final type in [
      SyncEntityType.folder,
      SyncEntityType.conversation,
      SyncEntityType.message,
      SyncEntityType.toolData,
      SyncEntityType.agentMemory,
      SyncEntityType.agentRun,
    ]) {
      expect(cloudRows(type), 0, reason: type.name);
    }
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });

  test('a lost answer to the first create is sent again once', () async {
    final folder = await insertTestFolder(db);
    await db
        .update(db.folders)
        .write(const FoldersCompanion(pendingSync: Value(true)));
    await insertTestSyncQueueItem(
      db,
      entityType: 'folder',
      entityId: folder.id,
    );
    final sentSyncIds = <Object?>[];
    adapter.onUpsertPayload = (table, rows) {
      if (table == 'sync_folders') {
        sentSyncIds.addAll(rows.map((row) => row['sync_id']));
      }
    };
    adapter.afterUpsert = (table) =>
        throw StateError('answer lost after the cloud stored the row');

    await drain();

    expect(cloudRows(SyncEntityType.folder), 1);
    final reservedSyncId = (await db.select(db.folders).get()).single.syncId;
    expect(reservedSyncId, isNotNull);
    expect(sentSyncIds, [reservedSyncId]);

    adapter.afterUpsert = null;
    await ageQueueAttempts();
    final resend = await drain();

    // The server refuses a second insert of a sync id it already holds; the
    // pull of the same cycle then reconciles the row with the cloud.
    expect(resend.error, 'REVISION_CONFLICT');
    expect(sentSyncIds, [reservedSyncId, reservedSyncId]);
    expect(cloudRows(SyncEntityType.folder), 1);

    final pull = await PullPipeline(
      db: db,
      encryption: encryption,
      auth: auth,
      queueManager: queueManager,
      supabase: adapter,
      cursors: CursorManager(db),
      state: state,
    ).apply();
    expect(pull.success, isTrue, reason: pull.error);
    await ageQueueAttempts();
    final settle = await drain();

    expect(settle.success, isTrue, reason: settle.error);
    expect(cloudRows(SyncEntityType.folder), 1);
    final settled = (await db.select(db.folders).get()).single;
    expect(settled.syncId, reservedSyncId);
    expect(settled.pendingSync, isFalse);
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });

  test('a settled row queued again is acknowledged without a write', () async {
    final folder = await insertTestFolder(db);
    await (db.update(db.folders)..where((row) => row.id.equals(folder.id)))
        .write(const FoldersCompanion(pendingSync: Value(true)));
    await insertTestSyncQueueItem(
      db,
      entityType: 'folder',
      entityId: folder.id,
    );
    expect((await drain()).success, isTrue);
    final syncId = (await db.select(db.folders).get()).single.syncId!;
    int cloudRevision() => server
        .findRow(userId: userId, type: SyncEntityType.folder, syncId: syncId)!
        .revision;
    final revision = cloudRevision();

    await insertTestSyncQueueItem(
      db,
      entityType: 'folder',
      entityId: folder.id,
      syncId: syncId,
      operation: SyncOperation.update,
      baseRevision: revision,
    );
    adapter.beforeUpsert = (table) =>
        throw StateError('A settled row must not reach $table');
    final result = await drain();

    expect(result.success, isTrue, reason: result.error);
    expect(cloudRevision(), revision);
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });

  test('rows of a Hermes chat stay local and do not block the queue', () async {
    final chat = await insertTestConversation(db, title: 'Hermes');
    await (db.update(
      db.conversations,
    )..where((row) => row.id.equals(chat.id))).write(
      const ConversationsCompanion(kind: Value(ConversationKind.hermesRelay)),
    );
    final message = await insertTestMessage(db, conversationId: chat.id);
    final toolData = await insertTestToolData(db, conversationId: chat.id);
    final memoryId = await insertMemory(
      'hermes',
      conversationId: chat.id,
      pendingSync: true,
    );
    await db
        .update(db.toolData)
        .write(const ToolDataCompanion(pendingSync: Value(true)));
    for (final (entityType, entityId) in [
      ('conversation', chat.id),
      ('message', message.id),
      ('tool_data', toolData.id),
      ('agent_memory', memoryId),
    ]) {
      await insertTestSyncQueueItem(
        db,
        entityType: entityType,
        entityId: entityId,
      );
    }
    final folder = await insertTestFolder(db);
    await (db.update(db.folders)..where((row) => row.id.equals(folder.id)))
        .write(const FoldersCompanion(pendingSync: Value(true)));
    await insertTestSyncQueueItem(
      db,
      entityType: 'folder',
      entityId: folder.id,
    );

    final result = await drain();

    expect(result.success, isTrue, reason: result.error);
    expect(cloudRows(SyncEntityType.folder), 1);
    expect(cloudRows(SyncEntityType.conversation), 0);
    expect(cloudRows(SyncEntityType.message), 0);
    expect(cloudRows(SyncEntityType.toolData), 0);
    expect(cloudRows(SyncEntityType.agentMemory), 0);
    expect(await db.select(db.syncQueue).get(), isEmpty);
    expect((await db.select(db.toolData).get()).single.pendingSync, isFalse);
    expect(
      (await db.select(db.agentMemories).get()).single.pendingSync,
      isFalse,
    );
  });

  test('a memory of a device-only type is never uploaded', () async {
    for (final pendingSync in [false, true]) {
      final memoryId = await insertMemory(
        'device-only-$pendingSync',
        type: AgentMemoryType.profile,
        pendingSync: pendingSync,
      );
      await insertTestSyncQueueItem(
        db,
        entityType: 'agent_memory',
        entityId: memoryId,
      );
    }

    final result = await drain();

    expect(result.success, isTrue, reason: result.error);
    expect(cloudRows(SyncEntityType.agentMemory), 0);
    expect(await db.select(db.syncQueue).get(), isEmpty);
    for (final kept in await db.select(db.agentMemories).get()) {
      expect(kept.pendingSync, isFalse);
    }
  });

  /// An archived memory whose [parent] was deleted before it got a sync id.
  Future<void> insertMemoryOfDeleted(String parent) async {
    final ofChat = parent == 'chat';
    final parentId = ofChat
        ? (await insertTestConversation(db, isDeleted: true)).id
        : (await insertTestProject(db, isDeleted: true)).id;
    await insertMemory(
      'gone-parent',
      type: AgentMemoryType.preference,
      conversationId: ofChat ? parentId : null,
      projectId: ofChat ? null : parentId,
      status: AgentMemoryStatus.archived,
    );
  }

  for (final (parent, rowExists) in [
    ('project', true),
    ('project', false),
    ('chat', true),
  ]) {
    test('an imported memory of a deleted $parent stays on the device '
        '($parent row kept: $rowExists)', () async {
      await insertMemoryOfDeleted(parent);
      if (!rowExists) {
        await db.customStatement('PRAGMA foreign_keys = OFF');
        await db.delete(db.projects).go();
      }
      when(() => auth.isAuthenticated).thenReturn(true);
      when(
        auth.getCloudAccountState,
      ).thenAnswer((_) async => SyncCloudAccountState.current);
      when(auth.ensureValidToken).thenAnswer((_) async => true);
      when(auth.ensureCurrentResetGeneration).thenAnswer((_) async => true);
      when(auth.getStoredResetGeneration).thenAnswer((_) async => 0);
      when(auth.bootstrapCiphertextSession).thenAnswer((_) async => true);
      when(auth.isArgon2idSyncWriteEnabled).thenAnswer((_) async => false);
      for (final begin in [
        auth.beginArgon2idSyncCiphertextMigration,
        auth.beginAadSyncCiphertextMigration,
      ]) {
        when(
          begin,
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.disabled);
      }
      final consent = MockSecureStorageService();
      when(() => consent.read('sync_enabled')).thenAnswer((_) async => 'true');
      final service = SyncService(
        db: db,
        consentStorage: consent,
        encryption: encryption,
        auth: auth,
        queueManager: queueManager,
        batteryService: BatteryService(),
        healthMonitor: SyncHealthMonitor(),
        sentry: SentryService(analytics: AnalyticsService()),
        supabase: adapter,
      );
      addTearDown(service.dispose);
      expect(await queueManager.enqueueAllForInitialSync(), 1);

      final result = await service.pushOnly();

      expect(result.success, isTrue, reason: result.error);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      expect(await queueManager.getPendingCount(), 0);
      expect(service.currentStatus.reason, SyncStatusReason.complete);
      expect(service.currentStatus.pendingChanges, 0);
      expect(cloudRows(SyncEntityType.agentMemory), 0);
      final kept = (await db.select(db.agentMemories).get()).single;
      expect(kept.isDeleted, isFalse);
      expect(kept.summary, 'Summary');
      expect(kept.syncId, isNull);
      expect(kept.pendingSync, isFalse);
    });
  }

  for (final parent in ['project', 'chat']) {
    test('Delete All in the archive removes an imported memory of a deleted '
        '$parent', () async {
      await insertMemoryOfDeleted(parent);
      expect(await queueManager.enqueueAllForInitialSync(), 1);
      await drain();

      final repository = AgentMemoryRepository(db, queueManager);
      expect(await repository.deleteArchivedLegacyMemories(), 1);

      expect(await repository.listArchivedLegacyMemories(), isEmpty);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });
  }

  test(
    'a chat memory of a deleted project does not wait for its chat',
    () async {
      final project = await insertTestProject(db, isDeleted: true);
      final chat = await insertTestConversation(db);
      await insertMemory(
        'chat-gone-project',
        conversationId: chat.id,
        projectId: project.id,
      );
      expect(await queueManager.enqueueAllForInitialSync(), 2);
      // The chat itself is not sent in this cycle.
      await queueManager.removeForEntity(
        entityType: 'conversation',
        entityId: chat.id,
      );

      final result = await drain();

      expect(result.success, isTrue, reason: result.error);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      expect(cloudRows(SyncEntityType.agentMemory), 0);
      final kept = (await db.select(db.agentMemories).get()).single;
      expect(kept.isDeleted, isFalse);
      expect(kept.pendingSync, isFalse);
    },
  );

  for (final (name, syncId, projectDeleted) in [
    ('an unsent memory of a live chat without an id', null, null),
    ('an unsent memory of a live project without an id', null, false),
    ('a memory with a cloud id of a deleted project without one', 'm-1', true),
  ]) {
    test('$name still waits', () async {
      final parentId = projectDeleted == null
          ? (await insertTestConversation(db)).id
          : (await insertTestProject(db, isDeleted: projectDeleted)).id;
      final memoryId = await insertMemory(
        'waiting',
        conversationId: projectDeleted == null ? parentId : null,
        projectId: projectDeleted == null ? null : parentId,
        syncId: syncId,
        pendingSync: true,
      );
      await insertTestSyncQueueItem(
        db,
        entityType: 'agent_memory',
        entityId: memoryId,
        syncId: syncId,
      );

      await drain();

      expect(await db.select(db.syncQueue).get(), hasLength(1));
      expect(cloudRows(SyncEntityType.agentMemory), 0);
      final waiting = (await db.select(db.agentMemories).get()).single;
      expect(waiting.pendingSync, isTrue);
      expect(waiting.syncId, syncId);
    });
  }

  test('a deleted project with an id still routes its memory', () async {
    final project = await insertTestProject(
      db,
      syncId: 'project-id',
      isDeleted: true,
    );
    await insertMemory('routed', projectId: project.id);
    expect(await queueManager.enqueueAllForInitialSync(), greaterThan(0));

    final result = await drain();

    expect(result.success, isTrue, reason: result.error);
    expect(cloudRows(SyncEntityType.agentMemory), 1);
  });

  for (final child in ['message', 'agent_run']) {
    test('an interrupted $child of a restored chat does not upload a second '
        'copy of the chat', () async {
      final chat = await insertTestConversation(db);
      await (db.update(db.conversations)..where((t) => t.id.equals(chat.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await queueManager.enqueueConversation(
        conversationId: chat.id,
        operation: SyncOperation.create,
      );
      expect((await drain()).success, isTrue);
      expect(cloudRows(SyncEntityType.conversation), 1);

      // A backup restored into the same account keeps the rows and clears
      // their cloud identity. The start-up recovery then ends what was running.
      await db.customStatement(
        'UPDATE conversations SET sync_id = NULL, synced_at = NULL, '
        'local_revision = 0, pending_sync = 0',
      );
      // Version 1.5.249 can leave a create entry of such a chat behind.
      await insertTestSyncQueueItem(
        db,
        entityType: 'conversation',
        entityId: chat.id,
      );
      if (child == 'message') {
        await insertTestMessage(
          db,
          conversationId: chat.id,
          role: MessageRole.assistant,
          status: MessageStatus.streaming,
        );
        final messages = MessageRepositoryImpl(db, queueManager);
        expect(await messages.reconcileInterruptedStreamingMessages(), 1);
      } else {
        final runId = await insertRun(chat.id, status: AgentRunStatus.running);
        final runs = AgentRunRepository(db, queueManager);
        expect(
          await runs.markRunTerminalIfActive(
            id: runId,
            status: AgentRunStatus.failed,
          ),
          isTrue,
        );
        // The pending audit at the end of a cycle queues such a run.
        await queueManager.enqueue(
          entityType: 'agent_run',
          entityId: runId,
          operation: SyncOperation.create,
          skipIfExists: true,
        );
      }

      for (var cycle = 0; cycle < 3; cycle++) {
        await drain();
        await ageQueueAttempts();
      }

      expect(cloudRows(SyncEntityType.conversation), 1);
      expect(cloudRows(SyncEntityType.message), 0);
      expect(cloudRows(SyncEntityType.agentRun), 0);
      final restored = (await db.select(db.conversations).get()).single;
      expect(restored.syncId, isNull);
      expect(
        (await db.select(db.syncQueue).get()).map((row) => row.entityType),
        contains(child),
      );
    });

    test('a waiting $child still queues its waiting chat', () async {
      final chat = await insertTestConversation(db);
      await (db.update(db.conversations)..where((t) => t.id.equals(chat.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      final childId = child == 'message'
          ? (await insertTestMessage(db, conversationId: chat.id)).id
          : await insertRun(chat.id);
      await db.customStatement(
        'UPDATE ${child}s SET pending_sync = 1 WHERE id = $childId',
      );
      await insertTestSyncQueueItem(db, entityType: child, entityId: childId);

      for (var cycle = 0; cycle < 2; cycle++) {
        await drain();
        await ageQueueAttempts();
      }

      expect(cloudRows(SyncEntityType.conversation), 1);
      expect(
        cloudRows(
          child == 'message' ? SyncEntityType.message : SyncEntityType.agentRun,
        ),
        1,
      );
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });
  }

  for (final parent in ['project', 'conversation']) {
    test('a memory whose $parent reference was cleared stays on the '
        'device', () async {
      if (parent == 'project') {
        final project = await insertTestProject(db, syncId: 'project-id');
        await insertMemory('detached', projectId: project.id);
        await db.delete(db.projects).go();
      } else {
        final chat = await insertTestConversation(db);
        await insertMemory('detached', conversationId: chat.id);
        await db.delete(db.conversations).go();
      }
      final detached = (await db.select(db.agentMemories).get()).single;
      expect(detached.scope.name, parent);
      expect(detached.projectId, isNull);
      expect(detached.conversationId, isNull);
      expect(await queueManager.enqueueAllForInitialSync(), 1);

      final result = await drain();

      expect(result.success, isTrue, reason: result.error);
      expect(cloudRows(SyncEntityType.agentMemory), 0);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      final kept = (await db.select(db.agentMemories).get()).single;
      expect(kept.isDeleted, isFalse);
      expect(kept.pendingSync, isFalse);
    });
  }

  test('the initial sweep sends a row with a blank sync id', () async {
    await insertTestFolder(db, syncId: '');

    expect(await queueManager.enqueueAllForInitialSync(), 1);
    expect((await db.select(db.folders).get()).single.syncId, isNull);
    final result = await drain();

    expect(result.success, isTrue, reason: result.error);
    expect(cloudRows(SyncEntityType.folder), 1);
    expect((await db.select(db.folders).get()).single.syncId, isNotEmpty);
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });
}
