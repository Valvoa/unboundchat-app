// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/revisions/data/providers/revision_compare_provider.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/migration/runtime_v2_data_migrator.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';

final class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
}

void main() {
  late AppDatabase db;
  late Directory root;
  late PathProviderPlatform previousPaths;
  late ProjectRepository projects;
  late AgentRunRepository runs;
  late AgentWorkspaceRepository artifacts;
  late DriftWorkspaceFileStore files;
  late ProviderContainer container;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    root = await Directory.systemTemp.createTemp('migrated-revision-compare-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
    AppDirectories.clearCache();
    db = AppDatabase.forTesting(NativeDatabase.memory());
    final storage = WorkspaceStoragePaths(Directory(p.join(root.path, 'v2')));
    projects = ProjectRepository(db, workspaceStorage: () async => storage);
    runs = AgentRunRepository(db);
    artifacts = AgentWorkspaceRepository(db);
    files = DriftWorkspaceFileStore(
      db,
      storage,
      legacyProjects: LegacyProjectMountBackend(projects),
    );
    container = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
  });

  tearDown(() async {
    container.dispose();
    await db.close();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previousPaths;
    await root.delete(recursive: true);
  });

  Future<({RevisionCompareTarget target, List<File> snapshots})>
  migrateProjectHistory() async {
    final project = await projects.createProject(name: 'Legacy project');
    final run = await runs.createRun(query: 'fixture', title: 'Historical run');
    final vault = await AppDirectories.getProjectVaultsDirectory(
      identity: db.localDataIdentity,
    );
    final snapshots = <File>[];
    const contents = ['before\nshared', 'after\nshared'];
    for (var index = 0; index < contents.length; index++) {
      final file = File(
        p.join(vault.path, 'legacy', 'v${index + 1}', 'notes.txt'),
      );
      await file.parent.create(recursive: true);
      await file.writeAsString(contents[index]);
      snapshots.add(file);
    }
    final legacyId = await db
        .into(db.projectFiles)
        .insert(
          ProjectFilesCompanion.insert(
            projectId: project.id,
            filePath: snapshots.last.path,
            fileName: 'notes.txt',
            kind: ProjectFileKind.document,
            fileSize: utf8.encode(contents.last).length,
            mimeType: const Value('text/plain'),
            contentHash: Value(
              sha256.convert(utf8.encode(contents.last)).toString(),
            ),
            currentRevision: const Value(2),
          ),
        );
    final legacyRevisions = <int>[];
    for (var index = 0; index < contents.length; index++) {
      legacyRevisions.add(
        await db
            .into(db.projectFileRevisions)
            .insert(
              ProjectFileRevisionsCompanion.insert(
                projectFileId: legacyId,
                revisionNumber: index + 1,
                filePath: snapshots[index].path,
                fileSize: utf8.encode(contents[index]).length,
                mimeType: const Value('text/plain'),
                contentHash: Value(
                  sha256.convert(utf8.encode(contents[index])).toString(),
                ),
                createdBy: const Value('agent'),
                agentRunId: Value(run.id),
              ),
            ),
      );
    }
    expect(await db.select(db.workspaceFiles).get(), isEmpty);
    final migration = RuntimeV2DataMigrator(
      db,
      files,
      DriftMemoryRepository(db),
    );
    expect(await migration.runPending(), isEmpty);
    expect(await migration.runPending(), isEmpty);
    final mapped = await (db.select(
      db.workspaceFiles,
    )..where((row) => row.legacyProjectFileId.equals(legacyId))).getSingle();
    final revisions = await (db.select(
      db.workspaceFileRevisions,
    )..where((row) => row.fileId.equals(mapped.id))).get();
    expect(
      revisions.map((row) => row.legacyProjectFileRevisionId),
      legacyRevisions,
    );
    expect(
      revisions.map((row) => row.storagePath),
      snapshots.map((file) => file.path),
    );
    final provider = agentRunWorkspaceRevisionsProvider((
      run.id,
      run.syncId!,
      0,
    ));
    // Keep the real run-resource owner alive through the subsequent edit and
    // comparison, as the open sheet does. The fixture container joins its
    // subscriptions at teardown before closing the native database.
    container.listen(provider, (_, _) {});
    final page = await container.read(provider.future);
    expect(page.total, 2);
    expect(
      page.items.map((item) => item.legacyProjectRevisionId).toSet(),
      legacyRevisions.toSet(),
    );
    expect(
      page.items.every((item) => item.target.fileUuid == mapped.fileUuid),
      isTrue,
    );
    return (target: page.items.first.target, snapshots: snapshots);
  }

  RevisionCompareController controller(RevisionCompareTarget target) =>
      RevisionCompareController(
        projectRepository: projects,
        workspaceRepository: artifacts,
        documentService: const AgentDocumentService(),
        workspaceStore: () async => files,
        workspaceOwnerIsCurrent: (candidate) => candidate == target,
      );

  test(
    'real migration keeps run revision pointers comparable after native edit',
    () async {
      final (:target, :snapshots) = await migrateProjectHistory();
      final entry = await files.writeText(
        target.scope!,
        target.path!,
        'latest\nshared',
        actor: WorkspaceActor.user,
        expectedRevision: 2,
      );
      expect(entry.fileUuid, target.fileUuid);
      final compare = controller(target);
      expect(
        (await compare.revisions(target)).map((row) => row.revisionNumber),
        [1, 2, 3],
      );
      final result = await compare.compare(
        target: target,
        baseRevision: 1,
        targetRevision: 2,
      );
      expect(result.status, RevisionCompareStatus.changed);
      expect(result.excerpts, containsAll(['- before', '+ after']));
      expect(await snapshots.first.readAsString(), 'before\nshared');
      expect(await snapshots.last.readAsString(), 'after\nshared');
      expect(
        (await files.readText(target.scope!, target.path!)).text,
        'latest\nshared',
      );
    },
  );

  test(
    'missing migrated historical bytes are unavailable without using head bytes',
    () async {
      final (:target, :snapshots) = await migrateProjectHistory();
      await snapshots.first.delete();
      final result = await controller(
        target,
      ).compare(target: target, baseRevision: 1, targetRevision: 2);
      expect(result.status, RevisionCompareStatus.unavailable);
      expect(result.excerpts, isEmpty);
      expect(await snapshots.last.readAsString(), 'after\nshared');
    },
  );

  test(
    'historical artifact target keeps its immutable store after workspace mapping',
    () async {
      final run = await runs.createRun(
        query: 'fixture',
        title: 'Historical artifact',
      );
      final artifact = await artifacts.createArtifact(
        run: run,
        fileName: 'notes.txt',
        content: 'artifact before\nshared',
        mimeType: 'text/plain',
      );
      await artifacts.updateArtifactContent(
        runId: run.id,
        fileId: artifact.id,
        content: 'artifact after\nshared',
        mimeType: 'text/plain',
      );
      final (:target, snapshots: _) = await migrateProjectHistory();
      await files.writeText(
        target.scope!,
        target.path!,
        'unrelated project bytes',
        actor: WorkspaceActor.user,
        expectedRevision: 2,
      );
      final artifactTarget = RevisionCompareTarget.agentArtifact(
        runId: run.id,
        fileId: artifact.id,
      );
      final result = await controller(
        target,
      ).compare(target: artifactTarget, baseRevision: 1, targetRevision: 2);
      expect(result.status, RevisionCompareStatus.changed);
      expect(
        result.excerpts,
        containsAll(['- artifact before', '+ artifact after']),
      );
      expect(
        result.excerpts.join('\n'),
        isNot(contains('unrelated project bytes')),
      );
    },
  );
}
