// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show ConversationKind;
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/projects/presentation/providers/runtime_project_providers.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/prompts/hermes_prompt_texts.dart'
    show contextFileMaxChars;

import '../../../../helpers/fake_workspace_file_store.dart';
import '../../../../helpers/test_data_builders.dart';
import '../../../../helpers/test_provider_overrides.dart';

Conversation _chat(int id, {int? folderId, int? projectId}) => Conversation(
  id: id,
  title: 'Chat $id',
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  isBookmarked: false,
  isAgentic: false,
  kind: ConversationKind.local,
  localRevision: 0,
  pendingSync: false,
  isDeleted: false,
  folderId: folderId,
  projectId: projectId,
);

Project _project(int id, {int? legacyFolderId}) => Project(
  id: id,
  name: 'Project $id',
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  legacyFolderId: legacyFolderId,
  localRevision: 0,
  pendingSync: false,
  isDeleted: false,
);

void main() {
  test('the editor meter uses the runtime context-file cap', () {
    expect(runtimeProjectInstructionsCap, contextFileMaxChars);
  });

  test('a chat in a folder whose project is not its own is reported', () {
    final affected = foldersNotFollowed(
      [
        _chat(1, folderId: 10, projectId: 2), // folder 10 is project 1
        _chat(2, folderId: 10, projectId: 1), // same project: fine
        _chat(3, folderId: 10), // folder only: it is in project 1
        _chat(4, projectId: 2), // project only
        _chat(5, folderId: 99, projectId: 2), // folder never migrated
      ],
      [_project(1, legacyFolderId: 10), _project(2)],
    );
    expect(affected.map((chat) => chat.id), [1]);
  });

  group('ProjectInstructionsStore', () {
    late FakeWorkspaceFileStore files;
    late ProjectInstructionsStore store;

    setUp(() {
      files = FakeWorkspaceFileStore();
      store = ProjectInstructionsStore(() async => files);
    });

    test('reads nothing, then what was saved, as the user', () async {
      expect((await store.read(7)).exists, isFalse);
      final saved = await store.save(7, '# Trip\n\nBudget: 2k');
      expect(saved.revision, 1);
      final read = await store.read(7);
      expect(read.text, '# Trip\n\nBudget: 2k');
      expect(read.revision, 1);
      final entry = await files.stat(
        const WorkspaceScopeBinding(projectId: 7),
        WorkspacePath.parse('/project/AGENTS.md'),
      );
      expect(entry!.lastWriter, WorkspaceActor.user);
      // Another project's mount is untouched.
      expect((await store.read(8)).exists, isFalse);
    });

    test('blank text removes the file', () async {
      await store.save(7, 'Keep it short.');
      final cleared = await store.save(7, '  \n', expectedRevision: 1);
      expect(cleared.exists, isFalse);
      expect(files.calls, contains('delete:/project/AGENTS.md'));
      expect((await store.read(7)).exists, isFalse);
    });

    test('a stale save does not overwrite a newer version', () async {
      await store.save(7, 'v1');
      await store.save(7, 'v2 from the agent', expectedRevision: 1);
      await expectLater(
        store.save(7, 'my older edit', expectedRevision: 1),
        throwsA(
          isA<WorkspaceException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.workspaceRevisionConflict,
          ),
        ),
      );
      expect((await store.read(7)).text, 'v2 from the agent');
    });
  });

  group('RuntimeProjectActions', () {
    late ProviderContainer container;
    late AppDatabase db;
    late DriftWorkspaceFileStore files;
    late Directory storageRoot;

    setUp(() async {
      storageRoot = Directory.systemTemp.createTempSync(
        'runtime_project_actions_test_',
      );
      final (:overrides, db: database) = createTestOverrides();
      db = database;
      final storage = WorkspaceStoragePaths(storageRoot);
      files = DriftWorkspaceFileStore(
        db,
        storage,
        legacyProjects: LegacyProjectMountBackend(
          ProjectRepository(db, workspaceStorage: () async => storage),
        ),
      );
      await db.customStatement(
        "INSERT INTO app_data_migrations (migration_key,status) VALUES ('workspace_project_files_v1','completed')",
      );
      container = ProviderContainer(
        overrides: [
          ...overrides.where(
            (override) => override.origin != syncQueueManagerProvider,
          ),
          syncQueueManagerProvider.overrideWithValue(SyncQueueManager(db)),
          projectRepositoryProvider.overrideWith(
            (ref) =>
                ProjectRepository(db, workspaceStorage: () async => storage),
          ),
          workspaceFileStoreProvider.overrideWith((ref) async => files),
        ],
      );
    });

    tearDown(() async {
      container.dispose();
      await db.close();
      await storageRoot.delete(recursive: true);
    });

    Future<Conversation> reload(int id) => (db.select(
      db.conversations,
    )..where((t) => t.id.equals(id))).getSingle();

    test('moving a chat sets its project, clears the old folder and marks it '
        'for sync', () async {
      final folder = await insertTestFolder(db, name: 'Trip');
      final project = await insertTestProject(db, name: 'Trip');
      final chat = await insertTestConversation(db, folderId: folder.id);

      await container
          .read(runtimeProjectActionsProvider)
          .moveChat(chat.id, project.id);

      final moved = await reload(chat.id);
      expect(moved.projectId, project.id);
      expect(moved.folderId, isNull);
      expect(moved.pendingSync, isTrue);
      expect(moved.localRevision, chat.localRevision + 2);
      expect((await db.select(db.syncQueue).get()).length, 1);

      await container
          .read(runtimeProjectActionsProvider)
          .moveChat(chat.id, null);
      expect((await reload(chat.id)).projectId, isNull);
    });

    test(
      'folder failure rolls back project and revision in a chat move',
      () async {
        final folder = await insertTestFolder(db, name: 'Trip');
        final project = await insertTestProject(db, name: 'Trip');
        final inserted = await insertTestConversation(db, folderId: folder.id);
        await (db.update(db.conversations)
              ..where((t) => t.id.equals(inserted.id)))
            .write(ConversationsCompanion(projectId: Value(project.id)));
        final chat = await reload(inserted.id);
        await db.customStatement(
          "CREATE TRIGGER reject_folder_clear BEFORE UPDATE OF folder_id ON conversations BEGIN SELECT RAISE(ABORT, 'injected folder failure'); END",
        );
        await expectLater(
          container.read(runtimeProjectActionsProvider).moveChat(chat.id, null),
          throwsA(isA<Exception>()),
        );
        final unchanged = await reload(chat.id);
        expect(unchanged.projectId, project.id);
        expect(unchanged.folderId, folder.id);
        expect(unchanged.localRevision, chat.localRevision);
        expect(unchanged.pendingSync, chat.pendingSync);
        expect(await db.select(db.syncQueue).get(), isEmpty);
      },
    );

    test(
      'project deletion clears visible and hidden chat links and keeps the agent',
      () async {
        final project = await insertTestProject(db, name: 'Project');
        await db.customStatement(
          "INSERT INTO hermes_gateway_accounts (id,gateway_id,display_label,local_device_id,availability) VALUES (1,'agent','Agent','device','available')",
        );
        await db.customStatement(
          "INSERT INTO conversations (id,title,kind,project_id) VALUES (101,'Normal','local',?),(102,'Empty agent','hermesRelay',?)",
          [project.id, project.id],
        );
        await db.customStatement(
          "INSERT INTO hermes_channel_bindings (conversation_id,gateway_account_id,channel_id,display_name,origin,availability) VALUES (102,1,'channel','Agent','owner','available')",
        );
        expect(
          await container
              .read(runtimeProjectActionsProvider)
              .delete(project.id),
          isTrue,
        );
        expect(
          await (db.select(
            db.conversations,
          )..where((c) => c.projectId.equals(project.id))).get(),
          isEmpty,
        );
        expect((await reload(101)).projectId, isNull);
        expect((await reload(102)).projectId, isNull);
        expect((await reload(102)).isDeleted, isFalse);
        expect(await db.select(db.hermesGatewayAccounts).get(), hasLength(1));
        expect(await db.select(db.hermesChannelBindings).get(), hasLength(1));
      },
    );

    test('deleting a project keeps its chats and deletes its files, '
        'instructions and skills', () async {
      final project = await insertTestProject(db, name: 'Thesis');
      final other = await insertTestProject(db, name: 'Other');
      final chat = await insertTestConversation(db);
      await (db.update(db.conversations)..where((t) => t.id.equals(chat.id)))
          .write(ConversationsCompanion(projectId: Value(project.id)));
      final scope = WorkspaceScopeBinding(projectId: project.id);
      for (final content in {
        '/project/AGENTS.md': '# Thesis',
        '/project/notes/outline.md': 'Outline',
        '/project/.skills/cite/SKILL.md': 'skill',
      }.entries) {
        await files.writeText(
          scope,
          WorkspacePath.parse(content.key),
          content.value,
          actor: WorkspaceActor.user,
        );
      }
      await files.writeText(
        WorkspaceScopeBinding(projectId: other.id),
        WorkspacePath.parse('/project/keep.md'),
        'kept',
        actor: WorkspaceActor.user,
      );

      await container.read(runtimeProjectActionsProvider).delete(project.id);

      final kept = await reload(chat.id);
      expect(kept.isDeleted, isFalse);
      expect(kept.projectId, isNull);
      expect(
        await files.list(
          scope,
          const WorkspacePath.root(WorkspaceMount.project),
          recursive: true,
        ),
        isEmpty,
      );
      expect(
        await files.list(
          scope,
          WorkspacePath.parse('/project/.skills'),
          recursive: true,
        ),
        isEmpty,
      );
      expect(
        await files.list(
          WorkspaceScopeBinding(projectId: other.id),
          const WorkspacePath.root(WorkspaceMount.project),
        ),
        hasLength(1),
      );
      final row = await (db.select(
        db.projects,
      )..where((t) => t.id.equals(project.id))).getSingle();
      expect(row.isDeleted, isTrue);
    });
  });
}
