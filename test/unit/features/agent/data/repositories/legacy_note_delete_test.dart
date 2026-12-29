// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/migration/runtime_v2_data_migrator.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../../../helpers/fake_supabase_adapter.dart';
import '../../../../../helpers/fake_sync_server.dart';
import '../../../../../helpers/mock_services.dart';
import '../../../../../helpers/sync_fixtures.dart';
import '../../../../../helpers/test_data_builders.dart';

/// "Delete old memories" on a database upgraded from schema 32, where the
/// chat notes older versions saved were copied into the memories and kept.
void main() {
  final savedAt = DateTime.utc(2025, 3, 2, 8);
  const brokenNote = '{"food": Kept broken note';

  late AppDatabase db;
  late DriftWorkspaceFileStore files;
  late SyncQueueManager queue;
  late AgentMemoryRepository repository;
  late int chatId;

  Future<int> insertNote(
    AppDatabase database,
    String data, {
    String category = 'meal',
    String? syncId,
    int? conversationId,
    String tags = '["Secret tag"]',
  }) => database
      .into(database.toolData)
      .insert(
        ToolDataCompanion.insert(
          conversationId: conversationId ?? chatId,
          category: category,
          data: data,
          tags: Value(tags),
          createdAt: Value(savedAt),
          updatedAt: Value(savedAt),
          syncId: Value(syncId),
          localRevision: Value(syncId == null ? 0 : 1),
        ),
      );

  Future<void> insertMemory(String uuid, {required String details}) => db
      .into(db.agentMemories)
      .insert(
        AgentMemoriesCompanion.insert(
          memoryUuid: uuid,
          type: AgentMemoryType.record,
          title: 'meal',
          summary: 'Old memory',
          detailsJson: Value(details),
          scope: AgentMemoryScope.conversation,
          conversationId: Value(chatId),
          status: const Value(AgentMemoryStatus.archived),
          createdAt: Value(savedAt),
        ),
      );

  /// Two notes of one chat, second, category and content, each copied by the
  /// real v33 backfill; the spaces tell them apart. [cleared] loses its id.
  Future<void> insertTwins({
    String otherTags = '["Secret tag"]',
    List<String> cleared = const [],
  }) async {
    await insertNote(db, '{"food":"Twin a"}', syncId: 'twin-a');
    await insertNote(
      db,
      '{"food": "Twin a"}',
      syncId: 'twin-b',
      tags: otherTags,
    );
    await db.migrateToolDataToAgentMemories();
    await db.customStatement(
      "UPDATE agent_memories SET status = 'archived' "
      "WHERE memory_uuid LIKE 'td_twin-%'",
    );
    for (final syncId in cleared) {
      await db.customStatement(
        'UPDATE tool_data SET sync_id = NULL WHERE sync_id = ?',
        [syncId],
      );
    }
    expect(await repository.listArchivedLegacyMemories(), hasLength(5));
  }

  Future<List<String>> liveNotes() async => [
    for (final note in await db.select(db.toolData).get())
      if (!note.isDeleted) note.data,
  ];

  /// Every note row, tombstones included, as text.
  Future<String> noteText() async =>
      (await db.select(db.toolData).get()).join('\n');

  setUp(() async {
    await Directory('build').create(recursive: true);
    final root = await Directory('build').createTemp('legacy-note-delete-');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/v32.sqlite');
    final before = AppDatabase.forTesting(NativeDatabase(file));
    chatId = (await insertTestConversation(before)).id;
    await insertTestMessage(
      before,
      conversationId: chatId,
      content: 'Kept message',
    );
    await insertNote(before, '{"food": "Secret soup"}', syncId: 'note-soup');
    await insertNote(
      before,
      '{"title": "Secret call"}',
      category: 'task',
      syncId: 'note-call',
    );
    await insertNote(before, '{"food": "Secret bread"}');
    await insertNote(before, brokenNote, syncId: 'note-broken');
    for (final column in ['sync_id', 'local_revision', 'pending_sync']) {
      await before.customStatement(
        'ALTER TABLE agent_memories DROP COLUMN $column',
      );
    }
    await before.customStatement('PRAGMA user_version = 32');
    await before.close();

    db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(() => db.close());
    files = DriftWorkspaceFileStore(
      db,
      WorkspaceStoragePaths(Directory('${root.path}/files')),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
    );
    expect(
      await RuntimeV2DataMigrator(
        db,
        files,
        DriftMemoryRepository(db),
      ).runPending(),
      isEmpty,
    );
    queue = SyncQueueManager(db);
    repository = AgentMemoryRepository(db, queue);
    expect(await repository.listArchivedLegacyMemories(), hasLength(3));
    expect(await liveNotes(), hasLength(4));
  });

  test('deleting old memories deletes the notes they were copied from, and '
      'counts memories only', () async {
    expect(await repository.deleteArchivedLegacyMemories(), 3);

    expect(await noteText(), isNot(contains('Secret soup')));
    expect(await noteText(), isNot(contains('Secret call')));
    expect(await noteText(), isNot(contains('Secret bread')));
    expect(await liveNotes(), [brokenNote]);
    final tombstones = await (db.select(
      db.toolData,
    )..where((t) => t.isDeleted.equals(true))).get();
    expect(tombstones.map((note) => note.syncId), ['note-soup', 'note-call']);
    for (final note in tombstones) {
      expect(note.category, isEmpty);
      expect(note.data, '{}');
      expect(note.tags, isNull);
      expect(note.pendingSync, isTrue);
      expect(note.localRevision, 2);
    }
    final queued = await (db.select(
      db.syncQueue,
    )..where((t) => t.entityType.equals('tool_data'))).get();
    expect(
      {for (final item in queued) item.syncId: item.operation},
      {'note-soup': SyncOperation.delete, 'note-call': SyncOperation.delete},
    );
  });

  test('without a sync queue the notes go too', () async {
    expect(await AgentMemoryRepository(db).deleteArchivedLegacyMemories(), 3);

    expect(await noteText(), isNot(contains('Secret soup')));
    expect(await noteText(), isNot(contains('Secret call')));
    expect(await noteText(), isNot(contains('Secret bread')));
    expect(await liveNotes(), [brokenNote]);
  });

  test('deleting one memory deletes only its own note', () async {
    expect(
      await repository.deleteArchivedLegacyMemories(uuids: {'td_note-soup'}),
      1,
    );

    expect(await liveNotes(), [
      '{"title": "Secret call"}',
      '{"food": "Secret bread"}',
      brokenNote,
    ]);
  });

  for (final (name, otherTags, cleared) in const [
    ('both named', '["Secret tag"]', <String>[]),
    ('only the kept one named', '["Secret tag"]', ['twin-a']),
    ('told apart by tags', '["Other tag"]', ['twin-a', 'twin-b']),
  ]) {
    test(
      'deleting one memory keeps the equal note of another: $name',
      () async {
        await insertTwins(otherTags: otherTags, cleared: cleared);

        await repository.deleteArchivedLegacyMemories(uuids: {'td_twin-a'});

        final left = await liveNotes();
        expect(left, contains('{"food": "Twin a"}'));
        expect(left, isNot(contains('{"food":"Twin a"}')));
      },
    );
  }

  test('of equal notes without ids each deleted memory takes one', () async {
    await insertTwins(cleared: ['twin-a', 'twin-b']);
    Future<int> twins() async =>
        (await liveNotes()).where((data) => data.contains('Twin')).length;

    await repository.deleteArchivedLegacyMemories(uuids: {'td_twin-a'});
    expect(await twins(), 1);
    await repository.deleteArchivedLegacyMemories(uuids: {'td_twin-b'});
    expect(await twins(), 0);
  });

  for (final cleared in const [
    <String>[],
    ['twin-a'],
    ['twin-a', 'twin-b'],
  ]) {
    test('deleting all takes equal notes and unreadable tags, '
        '${cleared.length} without ids', () async {
      await insertTwins(otherTags: 'broken', cleared: cleared);

      expect(await repository.deleteArchivedLegacyMemories(), 5);

      expect(await liveNotes(), [brokenNote]);
      expect(await noteText(), isNot(contains('Twin')));
    });
  }

  test('sync replaces the notes in the cloud with blank tombstones', () async {
    const userId = 'legacy-note-user';
    final server = FakeSyncServer.entitled();
    final adapter = FakeSupabaseAdapter(
      server.newClient(userId: userId),
      userEmail: '$userId@test.com',
    );
    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    final encryption = await initTestEncryption();
    final state = SyncStateMachine(
      SentryService(analytics: AnalyticsService()),
    );
    addTearDown(() async {
      state.dispose();
      await (adapter.auth as dynamic).dispose();
    });
    Future<void> sync() async {
      final result = await PushPipeline(
        db: db,
        encryption: encryption,
        auth: auth,
        queueManager: queue,
        supabase: adapter,
        state: state,
      ).drain();
      expect(result.success, isTrue, reason: result.error);
    }

    Future<(bool, String)> cloudNote(String syncId) async {
      final row = server.findRow(
        userId: userId,
        type: SyncEntityType.toolData,
        syncId: syncId,
      )!;
      final payload = await encryption.decryptToolData(
        EncryptedSyncData(
          encryptedContent: row.encryptedContent,
          nonce: row.nonce,
        ),
        context: SyncCiphertextContext(
          ownerUserId: userId,
          recordType: 'sync_tool_data',
          recordId: syncId,
          revision: row.revision,
        ),
      );
      return (row.isDeleted, jsonEncode(payload));
    }

    // No note is in this cloud yet, so all of them start without a sync id.
    await db.customStatement('UPDATE tool_data SET sync_id = NULL');
    await queue.enqueueAllForInitialSync();
    await sync();
    final syncIds = [
      for (final note in await db.select(db.toolData).get())
        if (note.data != brokenNote) note.syncId!,
    ];
    expect(syncIds, hasLength(3));
    for (final syncId in syncIds) {
      final (deleted, payload) = await cloudNote(syncId);
      expect(deleted, isFalse);
      expect(payload, contains('Secret'));
    }

    expect(await repository.deleteArchivedLegacyMemories(), 3);
    await sync();

    for (final syncId in syncIds) {
      final (deleted, payload) = await cloudNote(syncId);
      expect(deleted, isTrue);
      expect(payload, isNot(contains('Secret')));
      expect(payload, isNot(contains('meal')));
      expect(payload, isNot(contains('task')));
    }
    expect(await liveNotes(), [brokenNote]);
  });

  test('notes whose sync ids were cleared are found by chat, time and '
      'content', () async {
    await db.customStatement(
      'UPDATE tool_data SET sync_id = NULL, local_revision = 0',
    );
    final otherChat = await insertTestConversation(db);
    await insertNote(db, '{"food": "Other content"}');
    await insertNote(
      db,
      '{"food": "Secret soup"}',
      conversationId: otherChat.id,
    );

    expect(await repository.deleteArchivedLegacyMemories(), 3);

    final left = await db.select(db.toolData).get();
    expect(
      [for (final note in left) (note.conversationId, note.data)],
      [
        (chatId, brokenNote),
        (chatId, '{"food": "Other content"}'),
        (otherChat.id, '{"food": "Secret soup"}'),
      ],
    );
  });

  test('a row id or a blank sync id in the uuid never picks a note', () async {
    final byRowId = await insertNote(db, '{"food": "Kept by row id"}');
    await insertNote(db, '{"food": "Kept by blank id"}', syncId: '');
    const details = '{"category":"meal","data":{"food":"From elsewhere"}}';
    await insertMemory('td_local_$byRowId', details: details);
    await insertMemory('td_', details: details);

    expect(await repository.deleteArchivedLegacyMemories(), 5);

    expect(
      await liveNotes(),
      containsAll([
        '{"food": "Kept by row id"}',
        '{"food": "Kept by blank id"}',
      ]),
    );
  });

  test('unreadable notes and memory details stop nothing and pick no '
      'note', () async {
    await insertNote(db, '{"food": "Kept unnamed"}', syncId: 'note-unnamed');
    await insertMemory('td_unknown', details: '{"category": broken');

    expect(await repository.deleteArchivedLegacyMemories(), 4);

    expect(
      await liveNotes(),
      containsAll([brokenNote, '{"food": "Kept unnamed"}']),
    );
  });

  test('unreadable memory details still delete the note the sync id '
      'names', () async {
    await insertNote(db, '{"food": "Named"}', syncId: 'note-named');
    await insertMemory('td_note-named', details: '{"category": broken');

    expect(await repository.deleteArchivedLegacyMemories(), 4);

    expect(await liveNotes(), [brokenNote]);
  });

  test('the tracker, the task and the chat keep their content', () async {
    expect(await repository.deleteArchivedLegacyMemories(), 3);

    final tracker = utf8.decode(
      await files.readBytes(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/trackers/meal.csv'),
      ),
    );
    expect(tracker, contains('Secret soup'));
    expect(tracker, contains('Secret bread'));
    final task = (await db.select(db.tasks).get()).single;
    expect(task.notes, contains('Secret call'));
    expect((await db.select(db.conversations).get()).single.isDeleted, isFalse);
    final message = (await db.select(db.messages).get()).single;
    expect(message.content, 'Kept message');
    expect(message.isDeleted, isFalse);
    final found = await db
        .customSelect(
          "SELECT rowid FROM messages_fts WHERE messages_fts MATCH 'Kept'",
        )
        .get();
    expect(found, hasLength(1));
  });
}
