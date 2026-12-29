// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

final class _ProjectionReads extends QueryInterceptor {
  int largestString = 0;
  int mostRows = 0;
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.contains('revision_total')) {
      if (rows.length > mostRows) mostRows = rows.length;
      for (final row in rows) {
        expect(row.containsKey('metadata'), isFalse);
        expect(row.containsKey('storage_path'), isFalse);
        expect(row.containsKey('extracted_text'), isFalse);
        for (final value in row.values) {
          if (value is String && value.length > largestString) {
            largestString = value.length;
          }
        }
      }
    }
    return rows;
  }
}

void main() {
  test('screenshots do not count, while other hidden outputs stay visible', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    try {
      final run = await AgentRunRepository(
        db,
      ).createRun(query: 'browser', title: 'browser');
      await db.customStatement(
        "INSERT INTO conversations(id, title, created_at, updated_at) VALUES (7, 'fixture', 1, 1)",
      );
      // Exercise the actual SQL projection without touching screenshot bytes.
      Future<void> add(String path) async {
        await db.customStatement(
          "INSERT INTO workspace_files(file_uuid, scope, path, name, kind, origin, conversation_id, mime_type, size_bytes, storage_path, current_revision, created_at, updated_at) VALUES (?, 'chat', ?, 'fixture', 'image', 'agent', 7, 'image/png', 0, 'unused', 1, 1, 1)",
          [path.padRight(36, 'x'), path],
        );
        await db.customStatement(
          "INSERT INTO workspace_file_revisions(file_id, revision_number, storage_path, size_bytes, actor, origin_run_id, created_at) VALUES (last_insert_rowid(), 1, 'unused', 0, 'agent', ?, 1)",
          [run.id],
        );
        db.notifyUpdates({
          TableUpdate.onTable(db.workspaceFiles),
          TableUpdate.onTable(db.workspaceFileRevisions),
        });
      }

      await add('.images/first.png');
      await add('.images/second.png');
      final provider = agentRunWorkspaceRevisionsProvider((
        run.id,
        run.syncId!,
        0,
      ));
      final sub = container.listen(provider, (_, _) {});
      var page = await container.read(provider.future);
      expect(page.total, 0);
      expect(page.items, isEmpty);
      await add('.notes/task.md');
      container.invalidate(provider);
      page = await container.read(provider.future);
      expect(page.total, 1);
      expect(page.items.single.target.path!.display, '/chat/.notes/task.md');
      sub.close();
    } finally {
      container.dispose();
      await db.close();
    }
  });

  test(
    'workspace run projection pages exact metadata total and refuses run UUID reuse',
    () async {
      final reads = _ProjectionReads();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(reads),
      );
      final root = await Directory.systemTemp.createTemp(
        'workspace-run-projection-',
      );
      ProviderContainer? container;
      try {
        final storage = WorkspaceStoragePaths(root);
        final store = DriftWorkspaceFileStore(
          db,
          storage,
          legacyProjects: LegacyProjectMountBackend(
            ProjectRepository(db, workspaceStorage: () async => storage),
          ),
        );
        final runs = AgentRunRepository(db);
        final run = await runs.createRun(query: 'fixture', title: 'fixture');
        const scope = WorkspaceScopeBinding();
        final path = WorkspacePath.parse('/home/page.txt');
        await store.writeText(
          scope,
          path,
          'owned bytes',
          actor: WorkspaceActor.agent,
          originRunId: run.id,
        );
        final file = await db.select(db.workspaceFiles).getSingle();
        await db.customStatement(
          'WITH RECURSIVE numbers(n) AS (SELECT 2 UNION ALL SELECT n+1 FROM numbers WHERE n < 205) '
          'INSERT INTO workspace_file_revisions(file_id, revision_number, storage_path, size_bytes, actor, origin_run_id, created_at, metadata) '
          "SELECT ?, n, 'not-read-by-metadata', 0, 'agent', ?, n, replace(hex(zeroblob(10000)), '00', 'x') FROM numbers",
          [file.id, run.id],
        );
        container = ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(db)],
        );
        Future<AgentRunWorkspaceRevisionPage> page(
          int index, {
          String? syncId,
        }) async {
          final provider = agentRunWorkspaceRevisionsProvider((
            run.id,
            syncId ?? run.syncId!,
            index,
          ));
          final sub = container!.listen(provider, (_, _) {});
          try {
            return await container.read(provider.future);
          } finally {
            sub.close();
          }
        }

        final first = await page(0);
        final middle = await page(1);
        final last = await page(2);
        expect([first.total, middle.total, last.total], [205, 205, 205]);
        expect(
          [first.items.length, middle.items.length, last.items.length],
          [100, 100, 5],
        );
        expect(
          {
            for (final item in [...first.items, ...middle.items, ...last.items])
              item.revision,
          }.length,
          205,
        );
        expect(reads.mostRows, lessThanOrEqualTo(100));
        expect(reads.largestString, lessThanOrEqualTo(1024));
        final outside = await page(3);
        expect(outside.items, isEmpty);
        expect(outside.total, 205);
        expect((await page(0, syncId: 'another-run-lifetime')).total, 0);
        final barrier = container.read(localDataWorkAdmissionBarrierProvider);
        await barrier.closeAndWait();
        container.invalidate(
          agentRunWorkspaceRevisionsProvider((run.id, run.syncId!, 0)),
        );
        await expectLater(
          page(0),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
      } finally {
        container?.dispose();
        await db.close();
        await root.delete(recursive: true);
      }
    },
  );
}
