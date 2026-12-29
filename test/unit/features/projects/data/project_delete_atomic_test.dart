// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/projects/presentation/providers/runtime_project_providers.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';

final class _DeleteReads extends QueryInterceptor {
  int fileRows = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.toLowerCase().contains('workspace_files')) {
      fileRows += rows.length;
    }
    return rows;
  }
}

void main() {
  late AppDatabase db;
  late Directory root;
  late ProjectRepository projects;
  late _DeleteReads reads;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    reads = _DeleteReads();
    db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(reads));
    root = await Directory.systemTemp.createTemp('project-delete-atomic-');
    final storage = WorkspaceStoragePaths(root);
    projects = ProjectRepository(db, workspaceStorage: () async => storage);
    await db.customStatement(
      "INSERT INTO projects (id, name) VALUES (1, 'target'), (2, 'preserved')",
    );
    await db.customStatement(
      "INSERT INTO folders (id, name) VALUES (1, 'legacy')",
    );
    await db.customStatement(
      "INSERT INTO conversations (id, title, project_id, folder_id, local_revision) VALUES (1, 'target chat', 1, 1, 7), (2, 'other chat', 2, 1, 3)",
    );
    await db.batch((batch) {
      batch.insertAll(db.workspaceFiles, [
        for (var i = 0; i < 5001; i++)
          WorkspaceFilesCompanion.insert(
            fileUuid:
                '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
            scope: 'project',
            projectId: const Value(1),
            path: i == 5000 ? '.skills/hidden/SKILL.md' : 'nested/file-$i.txt',
            name: 'file-$i.txt',
            kind: 'document',
            sizeBytes: 0,
            storagePath: 'owned-$i/1.blob',
            origin: 'user',
            localRevision: const Value(4),
            pendingSync: Value(i.isEven),
          ),
        WorkspaceFilesCompanion.insert(
          fileUuid: '10000000-0000-4000-8000-000000000001',
          scope: 'project',
          projectId: const Value(2),
          path: 'keep.txt',
          name: 'keep.txt',
          kind: 'document',
          sizeBytes: 0,
          storagePath: 'other/1.blob',
          origin: 'user',
        ),
      ]);
    });
    reads.fileRows = 0;
  });

  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });

  test(
    'project deletion detaches chats and legacy folder links atomically',
    () async {
      expect(await projects.deleteProject(1), isTrue);
      final chat = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(1))).getSingle();
      expect(chat.projectId, isNull);
      expect(chat.folderId, isNull);
      expect(chat.isDeleted, isFalse);
      expect(chat.pendingSync, isTrue);
      expect(chat.localRevision, greaterThan(7));
      final other = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(2))).getSingle();
      expect(other.projectId, 2);
      expect(other.folderId, 1);
      expect(other.localRevision, 3);
    },
  );

  test(
    'project deletion covers hidden 5001-file cohort without materializing it',
    () async {
      expect(await projects.deleteProject(1), isTrue);
      final deletionReads = reads.fileRows;
      final result = await db
          .customSelect(
            'SELECT COUNT(*) AS n, SUM(pending_sync) AS pending FROM workspace_files WHERE project_id = 1 AND is_deleted = 1',
          )
          .getSingle();
      expect(result.read<int>('n'), 5001);
      expect(result.read<int>('pending'), 5001);
      expect(deletionReads, lessThanOrEqualTo(20));
      final other = await (db.select(
        db.workspaceFiles,
      )..where((t) => t.projectId.equals(2))).getSingle();
      expect(other.isDeleted, isFalse);
      expect(other.pendingSync, isFalse);
    },
  );

  test(
    'project confirmation count refuses a concurrent hidden descendant',
    () async {
      final count = await projects.countFilesForDeletion(1);
      expect(count, 5001);
      await db
          .into(db.workspaceFiles)
          .insert(
            WorkspaceFilesCompanion.insert(
              fileUuid: '30000000-0000-4000-8000-000000000001',
              scope: 'project',
              projectId: const Value(1),
              path: '.hidden/new.txt',
              name: 'new.txt',
              kind: 'document',
              sizeBytes: 0,
              storagePath: 'new/1.blob',
              origin: 'user',
            ),
          );
      await expectLater(
        projects.deleteProject(1, expectedFileCount: count),
        throwsA(
          isA<WorkspaceException>().having(
            (error) => error.errorCode,
            'code',
            AppErrorCode.workspaceRevisionConflict,
          ),
        ),
      );
      expect((await projects.getProject(1))?.isDeleted, isFalse);
      final live = await db
          .customSelect(
            'SELECT COUNT(*) AS n FROM workspace_files WHERE project_id = 1 AND is_deleted = 0',
          )
          .getSingle();
      expect(live.read<int>('n'), 5002);
      final chat = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(1))).getSingle();
      expect(chat.projectId, 1);
      expect(chat.folderId, 1);
      expect(chat.localRevision, 7);
      expect(chat.pendingSync, isFalse);
      expect(
        await projects.deleteProject(
          1,
          expectedFileCount: await projects.countFilesForDeletion(1),
        ),
        isTrue,
      );
    },
  );

  test(
    'project deletion rolls back files and chat links when project publication fails',
    () async {
      await db.customStatement(
        "CREATE TRIGGER reject_project_delete BEFORE UPDATE OF is_deleted ON projects WHEN NEW.id = 1 AND NEW.is_deleted = 1 BEGIN SELECT RAISE(ABORT, 'synthetic publication refusal'); END",
      );
      // The separate scale case covers all 5,001 files. Keep this causal
      // rollback control to one native file so the old action's per-file loop
      // cannot turn the ownership regression into a test deadline failure.
      await db.customStatement(
        "DELETE FROM workspace_files WHERE project_id = 1 AND path != 'nested/file-0.txt'",
      );
      await db.customStatement(
        "INSERT INTO app_data_migrations (migration_key, status) VALUES ('workspace_project_files_v1', 'completed')",
      );
      final storage = WorkspaceStoragePaths(root);
      final files = DriftWorkspaceFileStore(
        db,
        storage,
        legacyProjects: LegacyProjectMountBackend(projects),
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          projectRepositoryProvider.overrideWithValue(projects),
          conversationRepositoryProvider.overrideWithValue(
            ConversationRepositoryImpl(db),
          ),
          workspaceFileStoreProvider.overrideWith((ref) async => files),
        ],
      );
      try {
        await expectLater(
          container.read(runtimeProjectActionsProvider).delete(1),
          throwsA(isA<Exception>()),
        );
      } finally {
        container.dispose();
        await Future<void>.delayed(Duration.zero);
      }
      final project = await projects.getProject(1);
      expect(project?.isDeleted, isFalse);
      final result = await db
          .customSelect(
            'SELECT COUNT(*) AS n FROM workspace_files WHERE project_id = 1 AND is_deleted = 0',
          )
          .getSingle();
      expect(result.read<int>('n'), 1);
      final chat = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(1))).getSingle();
      expect(chat.projectId, 1);
      expect(chat.folderId, 1);
      expect(chat.localRevision, 7);
      expect(chat.pendingSync, isFalse);
    },
  );
}
