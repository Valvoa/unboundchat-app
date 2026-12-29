// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late SyncQueueManager queue;
  late AgentMemoryRepository repository;

  setUp(() {
    db = createTestDatabase();
    queue = SyncQueueManager(db);
    repository = AgentMemoryRepository(db, queue);
  });

  tearDown(() => db.close());

  Future<int> insert(
    String uuid, {
    AgentMemoryType type = AgentMemoryType.preference,
    AgentMemoryStatus status = AgentMemoryStatus.archived,
    String? syncId,
  }) => db
      .into(db.agentMemories)
      .insert(
        AgentMemoriesCompanion.insert(
          memoryUuid: uuid,
          type: type,
          title: 'Title $uuid',
          summary: 'Private text of $uuid',
          detailsJson: const Value('{"note":"private"}'),
          sourceLabel: const Value('private label'),
          provenanceJson: const Value('{"from":"chat"}'),
          confidenceReason: const Value('private reason'),
          scope: AgentMemoryScope.global,
          status: Value(status),
          syncId: Value(syncId),
          localRevision: Value(syncId == null ? 0 : 1),
        ),
      );

  Future<AgentMemory> row(String uuid) => (db.select(
    db.agentMemories,
  )..where((t) => t.memoryUuid.equals(uuid))).getSingle();

  void expectBlank(AgentMemory memory) {
    expect(memory.title, isEmpty);
    expect(memory.summary, isEmpty);
    expect(memory.detailsJson, isNull);
    expect(memory.sourceLabel, isNull);
    expect(memory.provenanceJson, isNull);
    expect(memory.confidenceReason, isNull);
  }

  test('a synced archived memory becomes a blank tombstone sync '
      'deletes', () async {
    await insert('synced', syncId: 'sync-1');
    await insert('kept', syncId: 'sync-2');

    final deleted = await repository.deleteArchivedLegacyMemories(
      uuids: {'synced'},
    );

    expect(deleted, 1);
    final tombstone = await row('synced');
    expect(tombstone.isDeleted, isTrue);
    expect(tombstone.pendingSync, isTrue);
    expect(tombstone.syncId, 'sync-1');
    expect(tombstone.localRevision, 2);
    expectBlank(tombstone);
    final queued = (await db.select(db.syncQueue).get()).single;
    expect(queued.entityType, 'agent_memory');
    expect(queued.entityId, tombstone.id);
    expect(queued.operation, SyncOperation.delete);
    expect(queued.syncId, 'sync-1');
    final kept = await row('kept');
    expect(kept.isDeleted, isFalse);
    expect(kept.summary, 'Private text of kept');
  });

  test('a memory the server never saw is deleted without a tombstone '
      'and keeps no text', () async {
    await insert('local');

    expect(await repository.deleteArchivedLegacyMemories(), 1);

    final deleted = await row('local');
    expect(deleted.isDeleted, isTrue);
    expect(deleted.pendingSync, isFalse);
    expectBlank(deleted);
    expect(await db.select(db.syncQueue).get(), isEmpty);
  });

  test('deleting all leaves MEMORY, USER and unarchived rows alone', () async {
    await insert('archived-1', syncId: 'sync-1');
    await insert('archived-task', type: AgentMemoryType.task, syncId: 'sync-2');
    await insert('active', status: AgentMemoryStatus.active);
    await insert(
      'store-memory',
      type: AgentMemoryType.memory,
      status: AgentMemoryStatus.active,
    );
    await insert(
      'store-user',
      type: AgentMemoryType.user,
      status: AgentMemoryStatus.active,
    );
    // The v2 stores are never archived; a row that somehow is still belongs
    // to them and is not the user's old memory.
    await insert('odd-store', type: AgentMemoryType.memory);

    expect(await repository.deleteArchivedLegacyMemories(), 2);

    for (final uuid in ['archived-1', 'archived-task']) {
      expect((await row(uuid)).isDeleted, isTrue, reason: uuid);
    }
    for (final uuid in ['active', 'store-memory', 'store-user', 'odd-store']) {
      final untouched = await row(uuid);
      expect(untouched.isDeleted, isFalse, reason: uuid);
      expect(untouched.summary, 'Private text of $uuid', reason: uuid);
    }
    expect(await repository.listArchivedLegacyMemories(), isEmpty);
  });

  test('uuids that are not archived delete nothing', () async {
    await insert('active', status: AgentMemoryStatus.active);

    expect(await repository.deleteArchivedLegacyMemories(uuids: {'active'}), 0);
    expect(await repository.deleteArchivedLegacyMemories(uuids: {}), 0);
    expect((await row('active')).isDeleted, isFalse);
  });
}
