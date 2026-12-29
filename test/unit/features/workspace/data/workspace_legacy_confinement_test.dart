// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../../../helpers/native_file_delegate.dart';

final class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
}

final class _ObserveReads extends NativeFileDelegate {
  _ObserveReads(super.native, this.read);
  final void Function() read;
  @override
  Future<Uint8List> readAsBytes() {
    read();
    return super.readAsBytes();
  }

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) {
    if (mode == FileMode.read) read();
    return super.open(mode: mode);
  }
}

void main() {
  late Directory root;
  late Directory vault;
  late AppDatabase db;
  late ProjectRepository projects;
  late DriftWorkspaceFileStore store;
  late PathProviderPlatform previousPaths;
  const scope = WorkspaceScopeBinding(projectId: 1);
  final path = WorkspacePath.parse('/project/notes.txt');

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    root = await Directory.systemTemp.createTemp(
      'workspace-legacy-confinement-',
    );
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
    AppDirectories.clearCache();
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customStatement(
      "INSERT INTO projects (id, name) VALUES (1, 'legacy')",
    );
    vault = await AppDirectories.getProjectVaultsDirectory(
      identity: db.localDataIdentity,
    );
    final storage = WorkspaceStoragePaths(
      Directory(p.join(root.path, 'workspace')),
    );
    projects = ProjectRepository(db, workspaceStorage: () async => storage);
    store = DriftWorkspaceFileStore(
      db,
      storage,
      legacyProjects: LegacyProjectMountBackend(projects),
    );
  });

  tearDown(() async {
    await db.close();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previousPaths;
    await root.delete(recursive: true);
  });

  Future<String> candidate(bool account) async {
    final real = File(
      account
          ? p.join(vault.path, 'accounts', 'a' * 64, 'private', 'notes.txt')
          : p.join(vault.path, 'owned', 'source.txt'),
    );
    await real.parent.create(recursive: true);
    await real.writeAsString('foreign needle content');
    if (account) return real.path;
    final link = Link(p.join(vault.path, 'owned', 'notes.txt'));
    await link.create(real.path);
    return link.path;
  }

  Future<void> seed(String locator, {required bool mapped}) async {
    final id = await db
        .into(db.projectFiles)
        .insert(
          ProjectFilesCompanion.insert(
            projectId: 1,
            filePath: locator,
            fileName: 'notes.txt',
            kind: ProjectFileKind.document,
            fileSize: 22,
          ),
        );
    final legacyRevision = await db
        .into(db.projectFileRevisions)
        .insert(
          ProjectFileRevisionsCompanion.insert(
            projectFileId: id,
            revisionNumber: 1,
            filePath: locator,
            fileSize: 22,
          ),
        );
    if (!mapped) return;
    await db.customStatement(
      "INSERT INTO app_data_migrations (migration_key, status) VALUES ('workspace_project_files_v1', 'completed')",
    );
    final fileId = await db
        .into(db.workspaceFiles)
        .insert(
          WorkspaceFilesCompanion.insert(
            fileUuid: '00000000-0000-4000-8000-000000000001',
            scope: 'project',
            projectId: const Value(1),
            path: 'notes.txt',
            name: 'notes.txt',
            kind: 'document',
            sizeBytes: 22,
            storagePath: locator,
            origin: 'user',
            legacyProjectFileId: Value(id),
          ),
        );
    await db
        .into(db.workspaceFileRevisions)
        .insert(
          WorkspaceFileRevisionsCompanion.insert(
            fileId: fileId,
            revisionNumber: 1,
            storagePath: locator,
            sizeBytes: 22,
            actor: 'user',
            legacyProjectFileRevisionId: Value(legacyRevision),
          ),
        );
  }

  for (final mapped in [false, true]) {
    for (final account in [true, false]) {
      test(
        'workspace legacy confinement ${mapped ? 'mapped' : 'unmigrated'} ${account ? 'Guest nested account' : 'symbolic link'} refuses before bytes',
        () async {
          final locator = await candidate(account);
          await seed(locator, mapped: mapped);
          var reads = 0;
          await IOOverrides.runZoned(
            () async {
              await expectLater(
                store.scan(
                  scope,
                  WorkspaceSearchQuery(root: path, pattern: 'needle'),
                ),
                throwsA(
                  isA<WorkspaceException>().having(
                    (error) => error.errorCode,
                    'errorCode',
                    AppErrorCode.workspacePathInvalid,
                  ),
                ),
              );
              await expectLater(
                store.readBytes(scope, path),
                throwsA(
                  isA<WorkspaceException>().having(
                    (error) => error.errorCode,
                    'errorCode',
                    AppErrorCode.workspacePathInvalid,
                  ),
                ),
              );
              await expectLater(
                store.readRevision(scope, path, 1),
                throwsA(
                  isA<WorkspaceException>().having(
                    (error) => error.errorCode,
                    'errorCode',
                    AppErrorCode.workspacePathInvalid,
                  ),
                ),
              );
              expect(reads, 0);
            },
            fseGetType: (name, links) => Zone.root.run(
              () => FileSystemEntity.type(name, followLinks: links),
            ),
            fseGetTypeSync: (name, links) => Zone.root.run(
              () => FileSystemEntity.typeSync(name, followLinks: links),
            ),
            stat: (name) => Zone.root.run(() => FileStat.stat(name)),
            statSync: (name) => Zone.root.run(() => FileStat.statSync(name)),
            createFile: (name) {
              final native = Zone.root.run(() => File(name));
              // Construct in the root zone and wrap only this exact candidate
              // and its resolved target, preserving real root checks.
              return name == locator || name.endsWith('source.txt')
                  ? _ObserveReads(native, () => reads++)
                  : native;
            },
          );
        },
      );
    }
  }

  test(
    'workspace legacy confinement preserves literal percent underscore and case owned bytes',
    () async {
      final source = File(p.join(vault.path, 'owned%_Case', 'notes.txt'));
      await source.parent.create(recursive: true);
      await source.writeAsString('owned needle content');
      await seed(source.path, mapped: true);
      final result = await store.scan(
        scope,
        WorkspaceSearchQuery(root: path, pattern: 'needle'),
      );
      expect(result.hits.single.preview, 'owned needle content');
      expect(await store.readBytes(scope, path), await source.readAsBytes());
      expect(
        await store.readRevision(scope, path, 1),
        await source.readAsBytes(),
      );
    },
  );
}
