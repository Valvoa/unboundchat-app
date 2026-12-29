// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/cascade_delete.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/sync/sync_generation_reconciliation.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

part 'runtime_v2_reset_legacy_fixtures.dart';

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _DeleteRefusalFile implements File {
  _DeleteRefusalFile(this.path, this.onDelete);
  final void Function() onDelete;
  @override
  final String path;
  @override
  Future<File> delete({bool recursive = false}) async {
    onDelete();
    throw FileSystemException(
      'synthetic cleanup refusal',
      path,
      const OSError('permission denied', 13),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('unexpected file method ${invocation.memberName}');
}

void main() {
  late AppDatabase db;
  late Directory app;
  late WorkspaceStoragePaths paths;
  late DriftWorkspaceFileStore store;
  late PathProviderPlatform previousPaths;
  final identity = LocalDataIdentity.authenticated('reset-owner-fixture');

  setUp(() async {
    app = await Directory.systemTemp.createTemp('runtime-reset-fixture-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(app.path);
    AppDirectories.clearCache();
    db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    final owned = await WorkspaceStoragePaths.forIdentity(identity);
    // Explicit mutable isolated native test root; production cleanup obtains
    // this partition path itself while the maintenance authority owns it.
    paths = WorkspaceStoragePaths(owned.root);
    store = DriftWorkspaceFileStore(
      db,
      paths,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => paths),
      ),
    );
  });
  tearDown(() async {
    await db.close();
    PathProviderPlatform.instance = previousPaths;
    AppDirectories.clearCache();
    await app.delete(recursive: true);
  });

  _legacyResetFixtures(() => db, () => store, () => paths);

  test(
    'cloud wins deletes eligible graph and owned current history, preserves readable local bytes',
    () async {
      final project = await ProjectRepository(
        db,
        workspaceStorage: () async => paths,
      ).createProject(name: 'Synced project');
      final chat = await db
          .into(db.conversations)
          .insertReturning(
            ConversationsCompanion.insert(
              title: 'Synced chat',
              projectId: Value(project.id),
              pendingSync: const Value(true),
            ),
          );
      final scope = WorkspaceScopeBinding(conversationId: chat.id);
      final syncedPath = WorkspacePath.parse('/chat/shared.md');
      await store.writeText(
        scope,
        syncedPath,
        'old synced bytes',
        actor: WorkspaceActor.user,
      );
      await store.writeText(
        scope,
        syncedPath,
        'current synced bytes',
        actor: WorkspaceActor.user,
      );
      final synced = await (db.select(
        db.workspaceFiles,
      )..where((row) => row.path.equals('shared.md'))).getSingle();
      final currentLocator = paths.absolute(synced.storagePath);
      final revisionLocator = paths.absolute(
        (await db.select(db.workspaceFileRevisions).get()).first.storagePath,
      );
      final protectedPath = WorkspacePath.parse('/chat/local.md');
      await store.writeText(
        scope,
        protectedPath,
        'private local bytes',
        actor: WorkspaceActor.user,
      );
      final protected = await (db.select(
        db.workspaceFiles,
      )..where((row) => row.path.equals('local.md'))).getSingle();
      await (db.update(
        db.workspaceFiles,
      )..where((row) => row.id.equals(protected.id))).write(
        const WorkspaceFilesCompanion(
          syncDisposition: Value('localOnly'),
          pendingSync: Value(false),
        ),
      );
      final recipe = DriftSkillRepository(db);
      await recipe.syncBundled({
        'reset-stock': SkillPackage(
          name: 'reset-stock',
          frontmatter: const {
            'name': 'reset-stock',
            'description': 'Stock fixture',
          },
          body: 'Stock',
          provenance: SkillProvenance.bundled,
        ),
      });
      await DriftTasksRepository(
        db,
      ).apply([const TaskCreate(title: 'Synced task')], actor: TaskActor.user);
      final unrelated = File(p.join(app.path, 'unrelated-owner', 'keep.bin'));
      await unrelated.parent.create(recursive: true);
      await unrelated.writeAsString('other owner bytes');

      await db.discardPreResetSyncableState();
      expect(await db.select(db.conversations).get(), isEmpty);
      expect(await db.select(db.projects).get(), isEmpty);
      expect(await db.select(db.tasks).get(), isEmpty);
      expect(await db.select(db.agentSkills).get(), isEmpty);
      expect(await db.select(db.agentSkillFiles).get(), isEmpty);
      expect(
        await db.select(db.runtimeV2FileCleanupIntents).get(),
        hasLength(1),
      );
      expect(await File(currentLocator).readAsString(), 'current synced bytes');
      await deleteRuntimeV2CleanupIntents(
        db,
        requireCurrent: () {},
        storage: paths,
      );
      expect(await File(currentLocator).exists(), isFalse);
      expect(await File(revisionLocator).exists(), isFalse);
      expect(await db.select(db.runtimeV2FileCleanupIntents).get(), isEmpty);
      expect(await unrelated.readAsString(), 'other owner bytes');
      final home = await store.list(
        const WorkspaceScopeBinding(),
        const WorkspacePath.root(WorkspaceMount.home),
      );
      expect(
        home.map((entry) => entry.path.display),
        contains('/home/recovered'),
      );
      final listed = await store.list(
        const WorkspaceScopeBinding(),
        const WorkspacePath.root(WorkspaceMount.home),
        recursive: true,
      );
      final local = listed.singleWhere(
        (entry) => entry.fileUuid == protected.fileUuid,
      );
      expect(
        utf8.decode(
          await store.readBytes(const WorkspaceScopeBinding(), local.path),
        ),
        'private local bytes',
      );
    },
  );

  test(
    'device wins resets every runtime parent child base without uploading localOnly bytes',
    () async {
      final repository = DriftSkillRepository(db);
      await repository.syncBundled({
        'reset-stock': SkillPackage(
          name: 'reset-stock',
          frontmatter: const {
            'name': 'reset-stock',
            'description': 'Stock fixture',
          },
          body: 'Stock',
          files: const {
            'references/readme.md': SkillFile(
              content: 'Reference',
              kind: SkillFileKind.references,
            ),
          },
          provenance: SkillProvenance.bundled,
        ),
      });
      final stock = await db.select(db.agentSkills).getSingle();
      final stockFile = await db.select(db.agentSkillFiles).getSingle();
      final project = await ProjectRepository(
        db,
        workspaceStorage: () async => paths,
      ).createProject(name: 'Project');
      await DriftTasksRepository(
        db,
      ).apply([const TaskCreate(title: 'Task')], actor: TaskActor.user);
      await store.writeText(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/eligible.md'),
        'eligible',
        actor: WorkspaceActor.user,
      );
      await store.writeText(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/private.md'),
        'local only',
        actor: WorkspaceActor.user,
      );
      await db.customStatement(
        "UPDATE workspace_files SET sync_disposition = CASE WHEN path = 'private.md' THEN 'localOnly' ELSE 'acknowledged' END, pending_sync = 0, local_revision = 12, sync_id = file_uuid",
      );
      await db
          .update(db.projects)
          .write(
            const ProjectsCompanion(
              localRevision: Value(14),
              pendingSync: Value(false),
            ),
          );
      final manager = SyncQueueManager(db);
      await manager.clearAllSyncIds();
      final head = await db.select(db.agentSkills).getSingle();
      final child = await db.select(db.agentSkillFiles).getSingle();
      expect(head.syncId, stock.syncId);
      expect(child.syncId, stockFile.syncId);
      expect(head.localRevision, 1);
      expect(child.localRevision, 1);
      expect(head.pendingSync, isTrue);
      expect(child.pendingSync, isTrue);
      final freshProject = await (db.select(
        db.projects,
      )..where((row) => row.id.equals(project.id))).getSingle();
      expect(freshProject.syncId, isNull);
      expect(freshProject.localRevision, 1);
      expect(freshProject.pendingSync, isTrue);
      final task = await db.select(db.tasks).getSingle();
      expect(task.syncId, isNull);
      expect(task.localRevision, 1);
      expect(task.pendingSync, isTrue);
      final files = await db.select(db.workspaceFiles).get();
      expect(
        files.singleWhere((file) => file.path == 'eligible.md').pendingSync,
        isTrue,
      );
      expect(
        files.singleWhere((file) => file.path == 'eligible.md').localRevision,
        1,
      );
      expect(
        files.singleWhere((file) => file.path == 'private.md').pendingSync,
        isFalse,
      );
      expect(
        files.singleWhere((file) => file.path == 'private.md').syncDisposition,
        'localOnly',
      );
      expect(await manager.getPendingCount(), 5);
    },
  );

  test(
    'native cleanup refusal retains durable intent and plaintext for strict retry',
    () async {
      await store.writeText(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/delete.md'),
        'owned plaintext',
        actor: WorkspaceActor.user,
      );
      final file = await db.select(db.workspaceFiles).getSingle();
      await db.discardPreResetSyncableState();
      final absolute = paths.absolute(file.storagePath);
      expect(await File(absolute).readAsString(), 'owned plaintext');
      expect(
        await db.select(db.runtimeV2FileCleanupIntents).get(),
        hasLength(1),
      );
      var refusals = 0;
      final nativeZone = Zone.current;
      await expectLater(
        IOOverrides.runZoned(
          () => deleteRuntimeV2CleanupIntents(
            db,
            requireCurrent: () {},
            storage: paths,
          ),
          // IOOverrides' default type implementation does not preserve the
          // native no-follow lookup on this Dart SDK. Forward it explicitly so
          // this fixture reaches the actual deletion rather than a missing path.
          fseGetType: (path, followLinks) => nativeZone.run(
            () => FileSystemEntity.type(path, followLinks: followLinks),
          ),
          createFile: (path) {
            if (p.equals(p.normalize(path), p.normalize(absolute))) {
              return _DeleteRefusalFile(path, () => refusals++);
            }
            return nativeZone.run(() => File(path));
          },
        ),
        throwsA(
          isA<FileSystemException>().having(
            (error) => error.osError?.errorCode,
            'errno',
            13,
          ),
        ),
      );
      expect(refusals, 1);
      expect(await File(absolute).readAsString(), 'owned plaintext');
      expect(
        await db.select(db.runtimeV2FileCleanupIntents).get(),
        hasLength(1),
      );
      await deleteRuntimeV2CleanupIntents(
        db,
        requireCurrent: () {},
        storage: paths,
      );
      expect(await File(absolute).exists(), isFalse);
      expect(await db.select(db.runtimeV2FileCleanupIntents).get(), isEmpty);
    },
  );

  test(
    'native cleanup refuses a link and retains the named owner without deleting external bytes',
    () async {
      await store.writeText(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/delete.md'),
        'owned plaintext',
        actor: WorkspaceActor.user,
      );
      final file = await db.select(db.workspaceFiles).getSingle();
      await db.discardPreResetSyncableState();
      final external = File(p.join(app.path, 'external-owner', 'keep.bin'));
      await external.parent.create(recursive: true);
      await external.writeAsString('external bytes');
      final linked = Link(p.join(paths.root.path, file.fileUuid, 'link'));
      await linked.create(external.path);
      await expectLater(
        deleteRuntimeV2CleanupIntents(
          db,
          requireCurrent: () {},
          storage: paths,
        ),
        throwsFormatException,
      );
      expect(
        await db.select(db.runtimeV2FileCleanupIntents).get(),
        hasLength(1),
      );
      expect(await external.readAsString(), 'external bytes');
      await linked.delete();
      await deleteRuntimeV2CleanupIntents(
        db,
        requireCurrent: () {},
        storage: paths,
      );
      expect(await external.readAsString(), 'external bytes');
    },
  );

  test(
    'all ordinary repository writes reject a retired graph before row mutation',
    () async {
      final barrier = LocalDataWorkAdmissionBarrier(identity);
      final skills = DriftSkillRepository(db, admission: barrier);
      final tasks = DriftTasksRepository(db, admission: barrier);
      await barrier.closeAndWait();
      await expectLater(
        skills.syncBundled({
          'late-stock': SkillPackage(
            name: 'late-stock',
            frontmatter: const {
              'name': 'late-stock',
              'description': 'Late fixture',
            },
            body: 'late',
            provenance: SkillProvenance.bundled,
          ),
        }),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      await expectLater(
        tasks.apply([
          const TaskCreate(title: 'late task'),
        ], actor: TaskActor.user),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      expect(await db.select(db.agentSkills).get(), isEmpty);
      expect(await db.select(db.tasks).get(), isEmpty);
    },
  );
}
