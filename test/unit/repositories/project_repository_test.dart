// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/projects/presentation/providers/runtime_project_providers.dart';
import 'package:unboundchat/core/errors/exceptions.dart';

import '../../helpers/test_database.dart';
import '../../helpers/silent_error_log_capture.dart';

class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.root);

  final String root;

  String _ensure(String name) {
    final directory = Directory(p.join(root, name));
    if (!directory.existsSync()) {
      directory.createSync(recursive: true);
    }
    return directory.path;
  }

  @override
  Future<String?> getTemporaryPath() async => _ensure('tmp');

  @override
  Future<String?> getApplicationSupportPath() async => _ensure('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _ensure('docs');

  @override
  Future<String?> getApplicationCachePath() async => _ensure('cache');
}

class _HeldProjectStorage extends WorkspaceStoragePaths {
  _HeldProjectStorage(super.root);
  final entered = Completer<void>();
  final release = Completer<void>();
  bool holdNext = true;
  @override
  Future<AdoptedWorkspaceBlob> adoptLegacyBytes({
    required String fileUuid,
    int? revision,
    required String source,
    required Directory allowedRoot,
    int maxBytes = 25 * 1024 * 1024,
  }) async {
    final prepared = await super.adoptLegacyBytes(
      fileUuid: fileUuid,
      revision: revision,
      source: source,
      allowedRoot: allowedRoot,
      maxBytes: maxBytes,
    );
    if (holdNext) {
      holdNext = false;
      entered.complete();
      await release.future;
    }
    return prepared;
  }
}

class _ProbingProjectStorage extends WorkspaceStoragePaths {
  _ProbingProjectStorage(super.root, this.database);
  final AppDatabase database;
  int copies = 0;

  @override
  Future<AdoptedWorkspaceBlob> adoptLegacyBytes({
    required String fileUuid,
    int? revision,
    required String source,
    required Directory allowedRoot,
    int maxBytes = 25 * 1024 * 1024,
  }) async {
    // Probe the actual native copy boundary. A query on another zone cannot
    // finish here if the producer already holds the database transaction.
    await Zone.root
        .run(() => database.customSelect('SELECT 1').get())
        .timeout(const Duration(seconds: 5));
    copies++;
    return super.adoptLegacyBytes(
      fileUuid: fileUuid,
      revision: revision,
      source: source,
      allowedRoot: allowedRoot,
      maxBytes: maxBytes,
    );
  }
}

void main() {
  late Directory tempRoot;
  late AppDatabase db;
  late ProjectRepository repository;
  late Project project;
  late WorkspaceStoragePaths storage;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync('project_repository_test_');
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    db = createTestDatabase();
    storage = WorkspaceStoragePaths(
      Directory(p.join(tempRoot.path, 'workspace')),
    );
    repository = ProjectRepository(db, workspaceStorage: () async => storage);
    project = await repository.createProject(name: 'Project Ops');
  });

  tearDown(() async {
    AppDirectories.clearCache();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  test('the /project copy of a legacy write is made before its transaction '
      'opens', () async {
    final probingStorage = _ProbingProjectStorage(storage.root, db);
    final probing = ProjectRepository(
      db,
      workspaceStorage: () async => probingStorage,
    );
    final created = await probing.writeTextFile(
      projectId: project.id,
      fileName: 'notes.md',
      content: 'one',
    );
    await probing.writeTextFile(
      projectId: project.id,
      fileName: 'notes.md',
      content: 'two',
      mode: ProjectVaultWriteMode.overwrite,
      fileId: created.id,
    );

    expect(probingStorage.copies, greaterThanOrEqualTo(2));
    final row = await db.select(db.workspaceFiles).getSingle();
    expect(row.currentRevision, 2);
    expect(await File(storage.absolute(row.storagePath)).readAsString(), 'two');
  });

  test(
    'one captured storage owner publishes native and mirrored project revisions',
    () async {
      var resolutions = 0;
      final owned = ProjectRepository(
        db,
        workspaceStorage: () async {
          resolutions++;
          return WorkspaceStoragePaths(storage.root);
        },
      );
      final first = await owned.writeTextFile(
        projectId: project.id,
        fileName: 'owner.md',
        content: 'before',
      );
      final second = await owned.writeTextFile(
        projectId: project.id,
        fileName: 'owner.md',
        fileId: first.id,
        mode: ProjectVaultWriteMode.overwrite,
        expectedRevision: 1,
        content: 'after',
      );
      expect(resolutions, 1);
      expect(second.currentRevision, 2);
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      expect(
        String.fromCharCodes(
          (await owned.readProjectFileRevisionBytes(
            projectId: project.id,
            fileId: first.id,
            revisionNumber: 1,
          ))!,
        ),
        'before',
      );
      expect(
        String.fromCharCodes(
          (await owned.readProjectFileBytes(
            projectId: project.id,
            fileId: first.id,
          ))!,
        ),
        'after',
      );
      expect(
        (await db.select(db.workspaceFileRevisions).get()).map(
          (row) => row.revisionNumber,
        ),
        [1, 2],
      );
    },
  );

  test('a legacy write that fails in its transaction leaves no copied '
      'blob behind', () async {
    final notes = await repository.writeTextFile(
      projectId: project.id,
      fileName: 'notes.md',
      content: 'one',
    );
    await repository.writeTextFile(
      projectId: project.id,
      fileName: 'other.md',
      content: 'other',
    );

    // Renaming onto a live /project path fails inside the transaction.
    await expectLater(
      repository.writeTextFile(
        projectId: project.id,
        fileName: 'other.md',
        content: 'two',
        mode: ProjectVaultWriteMode.overwrite,
        fileId: notes.id,
      ),
      throwsA(isA<ProjectFileOperationException>()),
    );

    final row = await (db.select(
      db.workspaceFiles,
    )..where((t) => t.legacyProjectFileId.equals(notes.id))).getSingle();
    final referenced = {
      for (final revision in await (db.select(
        db.workspaceFileRevisions,
      )..where((t) => t.fileId.equals(row.id))).get())
        storage.absolute(revision.storagePath),
    };
    final onDisk = Directory(
      p.join(storage.root.path, row.fileUuid),
    ).listSync().map((entry) => entry.path).toSet();
    expect(onDisk, referenced);
  });

  test('rename and delete mark a project for sync', () async {
    expect(project.pendingSync, isTrue);
    final renamed = await repository.updateProject(id: project.id, name: 'New');
    expect(renamed!.pendingSync, isTrue);
    // Still queued: every edit before the next push shares one revision.
    expect(renamed.localRevision, project.localRevision);

    // Once a push has acknowledged it, the next edit moves one revision up.
    await (db.update(db.projects)..where((t) => t.id.equals(project.id))).write(
      const ProjectsCompanion(pendingSync: Value(false)),
    );
    expect(await repository.deleteProject(project.id), isTrue);
    final deleted = await repository.getProject(
      project.id,
      includeDeleted: true,
    );
    expect(deleted!.pendingSync, isTrue);
    expect(deleted.localRevision, renamed.localRevision + 1);
  });

  test('a newly added file gets its /project workspace pointer', () async {
    final source = File(p.join(tempRoot.path, 'notes.txt'))
      ..writeAsStringSync('hello');
    final added = await repository.addFileFromPath(
      project: project,
      sourcePath: source.path,
      fileName: 'notes.txt',
    );

    final pointer = await db.select(db.workspaceFiles).getSingle();
    expect(pointer.legacyProjectFileId, added.id);
    expect(pointer.scope, 'project');
    expect(pointer.projectId, project.id);
    expect(pointer.path, 'notes.txt');
    // The row owns a copy of the bytes, so sync can upload it.
    expect(p.isAbsolute(pointer.storagePath), isFalse);
    expect(
      File(storage.absolute(pointer.storagePath)).readAsStringSync(),
      'hello',
    );
    final revision = await db.select(db.workspaceFileRevisions).getSingle();
    expect(revision.fileId, pointer.id);
    expect(revision.revisionNumber, 1);
  });

  test('rename rejects conflicts traversal and stale revisions', () async {
    final first = await repository.writeTextFile(
      projectId: project.id,
      fileName: 'first.txt',
      content: 'first',
    );
    await repository.writeTextFile(
      projectId: project.id,
      fileName: 'second.txt',
      content: 'second',
    );

    await expectLater(
      () => repository.renameFile(
        projectId: project.id,
        fileId: first.id,
        newFileName: 'second.txt',
      ),
      throwsA(
        isA<ProjectFileOperationException>().having(
          (error) => error.type,
          'type',
          ProjectFileOperationError.targetConflict,
        ),
      ),
    );
    await expectLater(
      () => repository.renameFile(
        projectId: project.id,
        fileId: first.id,
        newFileName: r'..\outside.txt',
      ),
      throwsA(
        isA<ProjectFileOperationException>().having(
          (error) => error.type,
          'type',
          ProjectFileOperationError.invalidFileName,
        ),
      ),
    );
    await expectLater(
      () => repository.renameFile(
        projectId: project.id,
        fileId: first.id,
        newFileName: 'renamed.txt',
        expectedRevision: 99,
      ),
      throwsA(
        isA<ProjectFileOperationException>().having(
          (error) => error.type,
          'type',
          ProjectFileOperationError.revisionConflict,
        ),
      ),
    );
  });

  test('copy creates files and overwrites through project revisions', () async {
    final source = await repository.writeTextFile(
      projectId: project.id,
      fileName: 'source.txt',
      content: 'source content',
    );
    final target = await repository.writeTextFile(
      projectId: project.id,
      fileName: 'target.txt',
      content: 'old target',
    );

    final copy = await repository.copyFile(
      projectId: project.id,
      sourceFileId: source.id,
      targetFileName: 'copy.txt',
      sourceExpectedRevision: source.currentRevision,
    );
    final overwritten = await repository.copyFile(
      projectId: project.id,
      sourceFileId: source.id,
      targetFileName: 'target.txt',
      overwriteTargetFileId: target.id,
      targetExpectedRevision: target.currentRevision,
    );

    expect(copy.fileName, 'copy.txt');
    expect(copy.currentRevision, 1);
    expect(
      await repository.readProjectFileText(
        projectId: project.id,
        fileId: copy.id,
      ),
      'source content',
    );
    expect(overwritten.id, target.id);
    expect(overwritten.currentRevision, 2);
    expect(
      await repository.readProjectFileText(
        projectId: project.id,
        fileId: target.id,
      ),
      'source content',
    );
    final revisions = await repository.getFileRevisions(
      projectId: project.id,
      fileId: target.id,
    );
    expect(revisions.map((revision) => revision.revisionNumber), [1, 2]);

    await expectLater(
      () => repository.copyFile(
        projectId: project.id,
        sourceFileId: source.id,
        targetFileName: 'target.txt',
        overwriteTargetFileId: target.id,
        targetExpectedRevision: 1,
      ),
      throwsA(
        isA<ProjectFileOperationException>().having(
          (error) => error.type,
          'type',
          ProjectFileOperationError.revisionConflict,
        ),
      ),
    );
    await expectLater(
      () => repository.copyFile(
        projectId: project.id,
        sourceFileId: source.id,
        targetFileName: 'copy.txt',
      ),
      throwsA(
        isA<ProjectFileOperationException>().having(
          (error) => error.type,
          'type',
          ProjectFileOperationError.targetConflict,
        ),
      ),
    );
  });

  test('copy rejects tampered paths outside project storage', () async {
    final outside = File(p.join(tempRoot.path, 'outside-project.txt'));
    await outside.writeAsString('outside');
    final fileId = await db
        .into(db.projectFiles)
        .insert(
          ProjectFilesCompanion.insert(
            projectId: project.id,
            filePath: outside.path,
            fileName: 'outside-project.txt',
            kind: ProjectFileKind.document,
            fileSize: outside.lengthSync(),
            createdAt: Value(DateTime(2026, 6, 29)),
            updatedAt: Value(DateTime(2026, 6, 29)),
            syncId: const Value('outside-project-file'),
          ),
        );

    await expectLater(
      () => repository.copyFile(
        projectId: project.id,
        sourceFileId: fileId,
        targetFileName: 'copy.txt',
      ),
      throwsA(
        isA<ProjectFileOperationException>().having(
          (error) => error.type,
          'type',
          ProjectFileOperationError.pathIsolationFailed,
        ),
      ),
    );
  });

  group('project workspace write-through', () {
    const scope = WorkspaceScopeBinding(projectId: 1);
    late DriftWorkspaceFileStore store;

    setUp(() {
      expect(project.id, scope.projectId);
      store = DriftWorkspaceFileStore(
        db,
        storage,
        legacyProjects: LegacyProjectMountBackend(repository),
      );
    });

    Future<void> switchProjectMount() => db.customStatement(
      'INSERT INTO app_data_migrations (migration_key,status) '
      "VALUES ('workspace_project_files_v1','completed')",
    );

    Future<WorkspaceFile> pointerFor(int legacyFileId) => (db.select(
      db.workspaceFiles,
    )..where((t) => t.legacyProjectFileId.equals(legacyFileId))).getSingle();

    // What runtime sync needs before it uploads a row: store-owned bytes
    // that match the row's size and hash.
    void expectUploadable(WorkspaceFile row) {
      expect(row.pendingSync, isTrue);
      expect(p.isAbsolute(row.storagePath), isFalse);
      final bytes = File(storage.absolute(row.storagePath)).readAsBytesSync();
      expect(bytes.length, row.sizeBytes);
      expect(sha256.convert(bytes).toString(), row.contentHash);
    }

    WorkspacePath path(String relative) =>
        WorkspacePath.parse('/project/$relative');

    test('before the switch, legacy writes keep /project current, so the '
        'switch shows the user their latest file', () async {
      final created = await repository.writeTextFile(
        projectId: project.id,
        fileName: 'notes.txt',
        content: 'one',
        createdBy: 'user',
      );
      await repository.writeTextFile(
        projectId: project.id,
        fileId: created.id,
        fileName: 'notes.txt',
        content: 'two',
        mode: ProjectVaultWriteMode.overwrite,
        createdBy: 'user',
      );
      await repository.renameFile(
        projectId: project.id,
        fileId: created.id,
        newFileName: 'renamed.txt',
      );

      await switchProjectMount();

      expect(await store.stat(scope, path('notes.txt')), isNull);
      final entry = await store.stat(scope, path('renamed.txt'));
      expect(entry?.revision, 2);
      expect((await store.readText(scope, path('renamed.txt'))).text, 'two');
      expect(
        (await store.revisions(
          scope,
          path('renamed.txt'),
        )).map((revision) => revision.revision),
        [1, 2],
      );
      expectUploadable(await pointerFor(created.id));

      expect(
        await repository.tombstoneFile(
          projectId: project.id,
          fileId: created.id,
        ),
        isTrue,
      );
      expect(await store.list(scope, path('')), isEmpty);
      expect((await pointerFor(created.id)).pendingSync, isTrue);
      expect(
        await repository.restoreFile(projectId: project.id, fileId: created.id),
        isTrue,
      );
      expect((await store.readText(scope, path('renamed.txt'))).text, 'two');
    });

    test('after the switch, a Drive import never takes the name of a file '
        'the agent wrote, and is queued for sync', () async {
      await switchProjectMount();
      await store.writeText(
        scope,
        path('report.txt'),
        'agent',
        actor: WorkspaceActor.agent,
      );

      // `agent_connector_import_drive_file_to_project` writes this way.
      final imported = await repository.writeBinaryFile(
        projectId: project.id,
        fileName: 'report.txt',
        bytes: utf8.encode('drive'),
        mimeType: 'text/plain',
      );

      expect(imported.fileName, 'report (2).txt');
      expect(
        (await store.readText(scope, path(imported.fileName))).text,
        'drive',
      );
      expect((await store.readText(scope, path('report.txt'))).text, 'agent');
      expect(
        (await store.list(scope, path(''))).map((entry) => entry.path.name),
        ['report (2).txt', 'report.txt'],
      );
      expectUploadable(await pointerFor(imported.id));
    });

    test('after the switch, a legacy overwrite continues from the newer '
        'workspace revision', () async {
      final created = await repository.writeTextFile(
        projectId: project.id,
        fileName: 'a.txt',
        content: 'legacy one',
      );
      await switchProjectMount();
      final agentEdit = await store.writeText(
        scope,
        path('a.txt'),
        'agent two',
        actor: WorkspaceActor.agent,
      );
      expect(agentEdit.revision, 2);

      final overwritten = await repository.writeTextFile(
        projectId: project.id,
        fileId: created.id,
        fileName: 'a.txt',
        content: 'legacy three',
        mode: ProjectVaultWriteMode.overwrite,
      );

      expect(overwritten.currentRevision, 3);
      expect((await store.readText(scope, path('a.txt'))).text, 'legacy three');
      expect(
        (await store.revisions(
          scope,
          path('a.txt'),
        )).map((revision) => revision.revision),
        [1, 2, 3],
      );
      expectUploadable(await pointerFor(created.id));
    });

    test('after the switch, rename, copy and restore refuse a path another '
        '/project file holds', () async {
      final created = await repository.writeTextFile(
        projectId: project.id,
        fileName: 'a.txt',
        content: 'a',
      );
      await switchProjectMount();
      await store.writeText(
        scope,
        path('b.txt'),
        'b',
        actor: WorkspaceActor.agent,
      );

      Matcher conflict = throwsA(
        isA<ProjectFileOperationException>().having(
          (error) => error.type,
          'type',
          ProjectFileOperationError.targetConflict,
        ),
      );
      await expectLater(
        () => repository.renameFile(
          projectId: project.id,
          fileId: created.id,
          newFileName: 'b.txt',
        ),
        conflict,
      );
      await expectLater(
        () => repository.copyFile(
          projectId: project.id,
          sourceFileId: created.id,
          targetFileName: 'b.txt',
        ),
        conflict,
      );
      expect(
        (await repository.getFile(
          projectId: project.id,
          fileId: created.id,
        ))!.fileName,
        'a.txt',
      );

      await repository.tombstoneFile(projectId: project.id, fileId: created.id);
      await store.writeText(
        scope,
        path('a.txt'),
        'new a',
        actor: WorkspaceActor.agent,
      );
      expect(
        await repository.restoreFile(projectId: project.id, fileId: created.id),
        isFalse,
      );
      expect((await store.readText(scope, path('a.txt'))).text, 'new a');
    });

    test('a legacy tombstone and a project deletion stamp the edit time '
        'sync settles conflicts by', () async {
      final a = await repository.writeTextFile(
        projectId: project.id,
        fileName: 'a.txt',
        content: 'a',
      );
      final b = await repository.writeTextFile(
        projectId: project.id,
        fileName: 'b.txt',
        content: 'b',
      );
      final before = DateTime.utc(2020);
      Future<void> backdate() => db
          .update(db.workspaceFiles)
          .write(WorkspaceFilesCompanion(updatedAt: Value(before)));

      await backdate();
      await repository.tombstoneFile(projectId: project.id, fileId: a.id);
      final tombstone = await pointerFor(a.id);
      expect(tombstone.isDeleted, isTrue);
      expect(tombstone.updatedAt.isAfter(before), isTrue);

      await backdate();
      await repository.deleteProject(project.id);
      final deleted = await pointerFor(b.id);
      expect(deleted.isDeleted, isTrue);
      expect(deleted.pendingSync, isTrue);
      expect(deleted.updatedAt.isAfter(before), isTrue);
    });

    test('deleting a project deletes its /project files', () async {
      await repository.writeTextFile(
        projectId: project.id,
        fileName: 'legacy.txt',
        content: 'legacy',
      );
      await switchProjectMount();
      await store.writeText(
        scope,
        path('agent.txt'),
        'agent',
        actor: WorkspaceActor.agent,
      );

      await repository.deleteProject(project.id);

      expect(await store.list(scope, path('')), isEmpty);
      final rows = await db.select(db.workspaceFiles).get();
      expect(rows.every((row) => row.isDeleted && row.pendingSync), isTrue);
    });

    test(
      'a file above the sync limit stays an unsynced vault pointer',
      () async {
        final small = ProjectRepository(
          db,
          workspaceStorage: () async => storage,
          maxSyncBytes: 3,
        );
        final created = await small.writeTextFile(
          projectId: project.id,
          fileName: 'big.txt',
          content: 'four',
        );

        final pointer = await pointerFor(created.id);
        expect(pointer.pendingSync, isFalse);
        expect(pointer.storagePath, created.filePath);
        await switchProjectMount();
        expect((await store.readText(scope, path('big.txt'))).text, 'four');
      },
    );
  });
  test(
    'above-limit overwrite preserves pointer and rejects stale revision',
    () async {
      final small = ProjectRepository(
        db,
        workspaceStorage: () async => storage,
        maxSyncBytes: 3,
      );
      final created = await small.writeTextFile(
        projectId: project.id,
        fileName: 'big.txt',
        content: 'four',
      );
      final updated = await small.writeTextFile(
        projectId: project.id,
        fileName: 'big.txt',
        content: 'five!',
        mode: ProjectVaultWriteMode.overwrite,
        fileId: created.id,
        expectedRevision: created.currentRevision,
      );
      final pointer = (await db.select(db.workspaceFiles).get()).single;
      expect(updated.currentRevision, 2);
      expect(pointer.currentRevision, 2);
      expect(pointer.pendingSync, isFalse);
      expect(pointer.storagePath, updated.filePath);
      expect(await File(pointer.storagePath).readAsString(), 'five!');
      await expectLater(
        small.writeTextFile(
          projectId: project.id,
          fileName: 'big.txt',
          content: 'stale',
          mode: ProjectVaultWriteMode.overwrite,
          fileId: created.id,
          expectedRevision: created.currentRevision,
        ),
        throwsStateError,
      );
      expect(
        (await small.getFile(
          projectId: project.id,
          fileId: created.id,
        ))!.currentRevision,
        2,
      );
    },
  );

  test(
    'deleted parent rejects held import and cleans both candidates',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final held = _HeldProjectStorage(storage.root);
      final delayed = ProjectRepository(db, workspaceStorage: () async => held);
      final source = File(p.join(tempRoot.path, 'private-canary.txt'));
      await source.writeAsString('private-canary');
      final pending = delayed.addFileFromPath(
        project: project,
        sourcePath: source.path,
        fileName: 'private-canary.txt',
      );
      final outcome = expectLater(
        pending,
        throwsA(
          isA<WorkspaceException>().having(
            (e) => e.errorCode,
            'code',
            AppErrorCode.workspaceMountUnavailable,
          ),
        ),
      );
      try {
        await held.entered.future.timeout(const Duration(seconds: 5));
        await repository.deleteProject(project.id);
      } finally {
        held.release.complete();
      }
      await outcome;
      expect(await db.select(db.projectFiles).get(), isEmpty);
      expect(await db.select(db.workspaceFiles).get(), isEmpty);
      expect(await db.select(db.projectFileRevisions).get(), isEmpty);
      expect(await db.select(db.workspaceFileRevisions).get(), isEmpty);
      final vaults = await AppDirectories.getProjectVaultsDirectory(
        identity: db.localDataIdentity,
      );
      expect(
        await vaults.list(recursive: true).where((e) => e is File).toList(),
        isEmpty,
      );
      expect(
        await storage.root
            .list(recursive: true)
            .where((e) => e is File)
            .toList(),
        isEmpty,
      );
      expect(logs.lines.join('\n'), contains('reason=project_deleted'));
      expect(
        logs.lines.join('\n'),
        contains('errorCode=workspace_mount_unavailable'),
      );
      expect(logs.lines.join('\n'), isNot(contains('private-canary')));
    },
  );

  test(
    'instructions reopen accepted UTF-8 saves through the workspace limit',
    () async {
      await db.customStatement(
        "INSERT INTO app_data_migrations (migration_key,status) VALUES ('workspace_project_files_v1','completed')",
      );
      final files = DriftWorkspaceFileStore(
        db,
        storage,
        legacyProjects: LegacyProjectMountBackend(repository),
      );
      final editor = ProjectInstructionsStore(() async => files);
      ProjectInstructionsDocument previous =
          ProjectInstructionsDocument.missing;
      for (final bytes in [
        1024 * 1024 + 4,
        DriftWorkspaceFileStore.maxFileBytes,
      ]) {
        final text = List.filled(bytes ~/ 4, '🙂').join();
        final saved = await editor.save(
          project.id,
          text,
          expectedRevision: previous.revision,
          expectedFileUuid: previous.fileUuid,
        );
        final reopened = await editor.read(project.id);
        expect(reopened.text, text);
        expect(reopened.revision, saved.revision);
        expect(reopened.fileUuid, saved.fileUuid);
        previous = saved;
      }
    },
  );

  test(
    'legacy instructions stale clear checks authoritative current revision',
    () async {
      final files = DriftWorkspaceFileStore(
        db,
        storage,
        legacyProjects: LegacyProjectMountBackend(repository),
      );
      final editor = ProjectInstructionsStore(() async => files);
      final first = await editor.save(project.id, 'Original');
      await editor.save(
        project.id,
        'Newer',
        expectedRevision: first.revision,
        expectedFileUuid: first.fileUuid,
      );
      await expectLater(
        editor.save(
          project.id,
          '',
          expectedRevision: first.revision,
          expectedFileUuid: first.fileUuid,
        ),
        throwsA(
          isA<WorkspaceException>().having(
            (error) => error.errorCode,
            'code',
            AppErrorCode.workspaceRevisionConflict,
          ),
        ),
      );
      expect((await editor.read(project.id)).text, 'Newer');
      expect((await repository.getFiles(project.id)).single.isDeleted, isFalse);
    },
  );

  test(
    'legacy instructions absent final CAS discards a held losing candidate',
    () async {
      final held = _HeldProjectStorage(storage.root);
      final heldRepository = ProjectRepository(
        db,
        workspaceStorage: () async => held,
      );
      final delayed = ProjectInstructionsStore(
        () async => DriftWorkspaceFileStore(
          db,
          held,
          legacyProjects: LegacyProjectMountBackend(heldRepository),
        ),
      );
      final ordinary = ProjectInstructionsStore(
        () async => DriftWorkspaceFileStore(
          db,
          storage,
          legacyProjects: LegacyProjectMountBackend(repository),
        ),
      );
      final losing = delayed.save(project.id, 'Delayed editor');
      final outcome = expectLater(
        losing,
        throwsA(
          isA<WorkspaceException>().having(
            (error) => error.errorCode,
            'code',
            AppErrorCode.workspaceRevisionConflict,
          ),
        ),
      );
      try {
        await held.entered.future.timeout(const Duration(seconds: 2));
        await ordinary.save(project.id, 'Winning editor');
      } finally {
        held.release.complete();
      }
      await outcome;
      expect((await ordinary.read(project.id)).text, 'Winning editor');
      expect((await repository.getFiles(project.id)).length, 1);
      final vaults = await AppDirectories.getProjectVaultsDirectory(
        identity: db.localDataIdentity,
      );
      final candidates = await vaults
          .list(recursive: true)
          .where((entity) => entity is File)
          .toList();
      expect(candidates.length, 1);
      expect(
        await File(candidates.single.path).readAsString(),
        'Winning editor',
      );
      expect(
        (await storage.root
                .list(recursive: true)
                .where((entity) => entity is File)
                .toList())
            .length,
        1,
      );
    },
  );

  test(
    'legacy instructions UUID guards a recreated revision-one lifetime',
    () async {
      final editor = ProjectInstructionsStore(
        () async => DriftWorkspaceFileStore(
          db,
          storage,
          legacyProjects: LegacyProjectMountBackend(repository),
        ),
      );
      final first = await editor.save(project.id, 'First');
      await editor.save(
        project.id,
        '',
        expectedRevision: first.revision,
        expectedFileUuid: first.fileUuid,
      );
      final second = await editor.save(project.id, 'Second');
      expect(second.revision, first.revision);
      expect(second.fileUuid, isNot(first.fileUuid));
      await expectLater(
        editor.save(
          project.id,
          'Stale',
          expectedRevision: first.revision,
          expectedFileUuid: first.fileUuid,
        ),
        throwsA(isA<WorkspaceException>()),
      );
      expect((await editor.read(project.id)).text, 'Second');
    },
  );
}
