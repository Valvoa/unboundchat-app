// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/runtime_hub_providers.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/domain/memory_store/legacy_archive_reader.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/migration/runtime_v2_data_migrator.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../../../../helpers/test_database.dart';

/// The eraser against a real database, workspace store and sync queue, with
/// the archive the storage migration itself wrote.
void main() {
  late AppDatabase db;
  late DriftWorkspaceFileStore files;
  late DriftMemoryRepository stores;
  late RuntimeHubArchiveEraser eraser;
  late Directory root;
  const home = WorkspaceScopeBinding();

  setUp(() async {
    db = createTestDatabase();
    root = Directory('build/runtime-hub-archive-eraser-test');
    if (await root.exists()) await root.delete(recursive: true);
    await root.create(recursive: true);
    files = DriftWorkspaceFileStore(
      db,
      WorkspaceStoragePaths(root),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
    );
    stores = DriftMemoryRepository(db);
    eraser = RuntimeHubArchiveEraser(
      AgentMemoryRepository(db, SyncQueueManager(db)),
      () async => files,
    );
    addTearDown(() async {
      await db.close();
      await root.delete(recursive: true);
    });
  });

  Future<void> legacy(
    String uuid,
    AgentMemoryType type,
    String title,
    String summary,
    DateTime createdAt, {
    String? syncId,
  }) => db
      .into(db.agentMemories)
      .insert(
        AgentMemoriesCompanion.insert(
          memoryUuid: uuid,
          type: type,
          title: title,
          summary: summary,
          detailsJson: const Value('Said at the offsite.'),
          scope: AgentMemoryScope.global,
          createdAt: Value(createdAt),
          updatedAt: Value(createdAt),
          syncId: Value(syncId),
          localRevision: Value(syncId == null ? 0 : 1),
        ),
      );

  RuntimeV2DataMigrator migrator() => RuntimeV2DataMigrator(db, files, stores);

  Future<String?> archiveText() async {
    if (await files.stat(home, runtimeHubMemoryArchivePath) == null) {
      return null;
    }
    return utf8.decode(
      await files.readBytes(home, runtimeHubMemoryArchivePath),
    );
  }

  /// Three facts for the archive and one task, then the real migration.
  Future<void> migrate() async {
    await legacy(
      'coffee',
      AgentMemoryType.preference,
      'Coffee order',
      'Takes coffee black, no sugar.',
      DateTime.utc(2026, 3, 2, 8),
      syncId: 'sync-coffee',
    );
    await legacy(
      'hosting',
      AgentMemoryType.decision,
      'Hosting choice',
      'Chose Hetzner over AWS.',
      DateTime.utc(2026, 5, 14, 10, 30),
      syncId: 'sync-hosting',
    );
    await legacy(
      'newsletter',
      AgentMemoryType.decision,
      'Newsletter cadence',
      'Goes out every second Thursday.',
      DateTime.utc(2026, 6, 1, 9),
    );
    await legacy(
      'bill',
      AgentMemoryType.task,
      'Pay the bill',
      'Before Friday.',
      DateTime.utc(2026, 6, 2, 9),
      syncId: 'sync-bill',
    );
    expect(await migrator().runPending(), isEmpty);
    expect(await archiveText(), contains('Chose Hetzner over AWS.'));
  }

  /// Every workspace blob this device keeps, as text: current revisions and
  /// the older ones the version history offers.
  Future<String> blobText() async => [
    for (final entity in root.listSync(recursive: true))
      if (entity is File) await entity.readAsString(),
  ].join('\n');

  Future<List<WorkspaceFileRevision>> archiveRevisions() async {
    final file = await (db.select(
      db.workspaceFiles,
    )..where((t) => t.path.equals('memory-archive.md'))).getSingle();
    return (db.select(
      db.workspaceFileRevisions,
    )..where((t) => t.fileId.equals(file.id))).get();
  }

  Future<AgentMemory> row(String uuid) => (db.select(
    db.agentMemories,
  )..where((t) => t.memoryUuid.equals(uuid))).getSingle();

  test(
    'deleting one fact tombstones its row and cuts only its block',
    () async {
      await migrate();
      final before = await stores.loadState();
      final hosting = parseRuntimeMemoryArchive(
        await archiveText(),
      ).singleWhere((fact) => fact.title == 'Hosting choice');

      expect(await eraser.deleteFact(hosting), 1);

      final tombstone = await row('hosting');
      expect(tombstone.isDeleted, isTrue);
      expect(tombstone.pendingSync, isTrue);
      expect(tombstone.summary, isEmpty);
      final queued = (await db.select(db.syncQueue).get()).where(
        (item) => item.entityId == tombstone.id,
      );
      expect(queued.single.operation, SyncOperation.delete);
      final text = await archiveText();
      expect(text, isNot(contains('Hosting choice')));
      expect(text, isNot(contains('Hetzner')));
      // Grouped by type: decisions come before preferences.
      expect(parseRuntimeMemoryArchive(text).map((fact) => fact.title), [
        'Newsletter cadence',
        'Coffee order',
      ]);
      for (final uuid in ['coffee', 'newsletter', 'bill']) {
        expect((await row(uuid)).isDeleted, isFalse, reason: uuid);
      }
      expect(await stores.loadState(), _sameState(before));
      // No older version of the archive keeps the deleted fact.
      expect(await archiveRevisions(), hasLength(1));
      expect(await blobText(), isNot(contains('Hetzner')));
      expect(
        await files.revisions(home, runtimeHubMemoryArchivePath),
        hasLength(1),
      );
    },
  );

  test('deleting the last fact removes the archive', () async {
    await migrate();
    for (final fact in parseRuntimeMemoryArchive(await archiveText())) {
      await eraser.deleteFact(fact);
    }

    expect(await archiveText(), isNull);
    for (final uuid in ['coffee', 'hosting', 'newsletter']) {
      expect((await row(uuid)).isDeleted, isTrue, reason: uuid);
    }
    // The task moved to Tasks; its archived source row was not a fact here.
    expect((await row('bill')).isDeleted, isFalse);
  });

  test('delete all tombstones every archived row, removes the archive and '
      'leaves MEMORY, USER and Tasks alone', () async {
    await migrate();
    await stores.addFromArchive(
      'Prefers metric units.',
      target: HermesMemoryTarget.user,
    );
    final before = await stores.loadState();
    expect(before.memoryEntries, hasLength(1)); // the migration's seed

    expect(await eraser.deleteAll(), 4);

    for (final uuid in ['coffee', 'hosting', 'newsletter', 'bill']) {
      final deleted = await row(uuid);
      expect(deleted.isDeleted, isTrue, reason: uuid);
      expect(deleted.summary, isEmpty, reason: uuid);
    }
    expect(await archiveText(), isNull);
    // The deleted file row is what sync uploads as the tombstone; it keeps no
    // copy of the archive as extracted text.
    final fileRow = await (db.select(
      db.workspaceFiles,
    )..where((t) => t.path.equals('memory-archive.md'))).getSingle();
    expect(fileRow.isDeleted, isTrue);
    expect(fileRow.extractedText, isNull);
    // No version of the archive remains on this device.
    expect(await archiveRevisions(), isEmpty);
    final kept = await blobText();
    for (final text in ['Takes coffee', 'Hetzner', 'second Thursday']) {
      expect(kept, isNot(contains(text)), reason: text);
    }
    expect(await stores.loadState(), _sameState(before));
    expect((await db.select(db.tasks).get()).single.title, 'Pay the bill');

    // A later pass (startup or post-sync) brings nothing back.
    expect(
      await migrator().runPending(trigger: RuntimeV2MigrationTrigger.syncPull),
      isEmpty,
    );
    expect(await archiveText(), isNull);
    expect(
      await AgentMemoryRepository(db).listArchivedLegacyMemories(),
      isEmpty,
    );
  });

  test('a fact typed into the archive by hand leaves the file and deletes '
      'no row', () async {
    await migrate();
    final entry = (await files.stat(home, runtimeHubMemoryArchivePath))!;
    await files.writeText(
      home,
      runtimeHubMemoryArchivePath,
      '${await archiveText()}\n### My own note\nBuy oat milk.\n',
      actor: WorkspaceActor.user,
      expectedRevision: entry.revision,
    );
    final mine = parseRuntimeMemoryArchive(
      await archiveText(),
    ).singleWhere((fact) => fact.title == 'My own note');

    expect(await eraser.deleteFact(mine), 0);

    expect(await archiveText(), isNot(contains('oat milk')));
    expect(parseRuntimeMemoryArchive(await archiveText()), hasLength(3));
    expect(
      await AgentMemoryRepository(db).listArchivedLegacyMemories(),
      hasLength(4),
    );
  });
}

Matcher _sameState(MemoryStoreState state) => isA<MemoryStoreState>()
    .having((s) => s.memoryEntries, 'memoryEntries', state.memoryEntries)
    .having((s) => s.userEntries, 'userEntries', state.userEntries);
