// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/storage/private_files/private_file_envelope.dart';
import 'package:unboundchat/services/storage/private_files/private_file_keys.dart';
import 'package:unboundchat/services/storage/private_files/private_file_manifest.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import 'package:unboundchat/services/storage/private_files/private_file_store_impl.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../../../helpers/service_failure_logs.dart';
import '../../../../helpers/test_database.dart';

class _Bootstrap extends SecureStorageService {
  String? value;
  @override
  Future<String?> readPrivateFileBootstrap() async => value;
  @override
  Future<void> writePrivateFileBootstrap(String value) async =>
      this.value = value;
  @override
  Future<void> deletePrivateFileBootstrap() async => value = null;
}

class _StagedStorage extends WorkspaceStoragePaths {
  _StagedStorage(
    super.root, {
    required super.identity,
    required super.admission,
  });
  Future<void> Function()? onStaged;
  @override
  Future<String> writeUnique(String fileUuid, Uint8List bytes) async {
    final locator = await super.writeUnique(fileUuid, bytes);
    await onStaged?.call();
    return locator;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const scope = WorkspaceScopeBinding(projectId: 1, conversationId: 1);
  const actor = WorkspaceActor.user;
  for (final private in [false, true]) {
    group(private ? 'private' : 'physical', () {
      late AppDatabase db;
      late Directory root;
      late DriftWorkspaceFileStore store;
      late _StagedStorage paths;
      late ManifestPrivateFileStore engine;
      late _Bootstrap bootstrap;
      PrivateFileOperationOwner? owner;
      Future<WorkspaceEntry> write(String path) => store.writeText(
        scope,
        WorkspacePath.parse(path),
        'synthetic',
        actor: actor,
      );
      Future<void> seed(String path) => db.customStatement(
        "INSERT INTO workspace_files(file_uuid,scope,path,name,kind,size_bytes,storage_path,origin) "
        "VALUES('competing','home',?,'synthetic','document',0,'legacy/synthetic','user')",
        [path],
      );
      setUp(() async {
        db = createTestDatabase();
        root = await Directory('build').createTemp('workspace-prefix-');
        final admission = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
        paths = _StagedStorage(
          Directory('${root.path}/physical'),
          identity: db.localDataIdentity,
          admission: admission,
        );
        PrivateWorkspaceBackend? backend;
        if (private) {
          final cipher = await Directory('${root.path}/cipher').create();
          bootstrap = _Bootstrap();
          owner = await PrivateFileOperationOwner.acquire(
            identity: db.localDataIdentity,
            admission: admission,
            exports: LocalDataExportOperationBarrier(),
            lockDirectory: cipher,
          );
          engine = ManifestPrivateFileStore(
            root: cipher,
            manifest: PrivateFileManifest(
              database: db,
              bootstrap: bootstrap,
              owner: owner!,
            ),
            envelope: PrivateFileEnvelope(
              keys: PrivateFileKeys(readRoot: (_) async => '1' * 64),
            ),
          );
          backend = engine.bindWorkspaceBackend(
            database: db,
            secureStorage: bootstrap,
          );
        }
        store = DriftWorkspaceFileStore(
          db,
          paths,
          legacyProjects: LegacyProjectMountBackend(
            ProjectRepository(db, workspaceStorage: () async => paths),
          ),
          privateBackend: backend,
        );
        await db.customStatement(
          "INSERT INTO projects(id,name) VALUES(1,'synthetic')",
        );
        await db.customStatement(
          "INSERT INTO conversations(id,title) VALUES(1,'synthetic')",
        );
        await db.customStatement(
          "INSERT INTO app_data_migrations(migration_key,status) VALUES('workspace_project_files_v1','completed')",
        );
      });
      tearDown(() async {
        await owner?.close();
        owner = null;
        await db.close();
        await root.delete(recursive: true);
      });

      for (final mount in ['home', 'chat', 'project']) {
        for (final ancestor in [true, false]) {
          test(
            'prefix conflict on $mount write with ${ancestor ? 'ancestor' : 'descendant'}',
            () async {
              final logs = captureServiceFailureLogs();
              final base = '/$mount/reports';
              final original = await write(ancestor ? base : '$base/a.txt');
              await expectLater(
                write(ancestor ? '$base/a.txt' : base),
                throwsA(
                  isA<LoggableError>().having(
                    (e) => e.errorCode,
                    'code',
                    AppErrorCode.workspaceRevisionConflict,
                  ),
                ),
              );
              expect(
                await store.readBytes(scope, original.path),
                'synthetic'.codeUnits,
              );
              expect(
                (await store.list(
                  scope,
                  WorkspacePath.parse('/$mount'),
                  recursive: true,
                )).length,
                1,
              );
              expect(
                logs,
                contains(
                  allOf(
                    contains('event=agent.workspace_file_mutation.degraded'),
                    contains('errorCode=workspace_revision_conflict'),
                  ),
                ),
              );
            },
          );
          test(
            'prefix conflict on $mount rename with ${ancestor ? 'ancestor' : 'descendant'}',
            () async {
              final base = '/$mount/reports';
              await write(ancestor ? base : '$base/a.txt');
              final source = await write('/$mount/source.txt');
              await expectLater(
                store.move(
                  scope,
                  source.path,
                  WorkspacePath.parse(ancestor ? '$base/a.txt' : base),
                  actor: actor,
                ),
                throwsA(
                  isA<WorkspaceException>().having(
                    (e) => e.errorCode,
                    'code',
                    AppErrorCode.workspaceRevisionConflict,
                  ),
                ),
              );
              expect(await store.stat(scope, source.path), isNotNull);
            },
          );
        }
      }
      test(
        'prefix boundaries preserve case, literal wildcards, scopes and tombstones',
        () async {
          await write('/home/reports/a.txt');
          await write('/home/Reports');
          await write('/home/reports0');
          await write('/home/rep%_/a.txt');
          await write('/home/repXX');
          await write('/chat/reports');
          final deleted = await write('/home/deleted');
          await store.delete(scope, deleted.path, actor: actor);
          await write('/home/deleted/a.txt');
          await expectLater(
            write('/home/rep%_'),
            throwsA(isA<LoggableError>()),
          );
          await write('/project/reports');
        },
      );
      test('moving source is excluded from prefix conflicts', () async {
        final source = await write('/home/reports/a.txt');
        final parent = await store.move(
          scope,
          source.path,
          WorkspacePath.parse('/home/reports'),
          actor: actor,
        );
        final child = await store.move(
          scope,
          parent.path,
          WorkspacePath.parse('/home/reports/b.txt'),
          actor: actor,
        );
        expect(child.fileUuid, source.fileUuid);
        expect(await store.readBytes(scope, child.path), 'synthetic'.codeUnits);
      });
      for (final ancestor in [true, false]) {
        test(
          'prefix conflict added after staging is refused (${ancestor ? 'ancestor' : 'descendant'})',
          () async {
            final logs = captureServiceFailureLogs();
            final target = ancestor ? 'reports/a.txt' : 'reports';
            final competing = ancestor ? 'reports' : 'reports/a.txt';
            if (private) {
              final expectation = await engine.captureWorkspacePublication(
                PrivateWorkspaceWrite(
                  scope: PrivateWorkspaceScope.home,
                  fileUuid: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
                  path: target,
                  mimeType: 'text/plain',
                  kind: PrivateWorkspaceKind.document,
                  actor: PrivateWorkspaceActor.user,
                ),
              );
              final candidate = await engine.prepareWorkspacePublication(
                PrivateFileBinding(
                  owner: db.localDataIdentity,
                  objectId: 'candidate',
                  revision: 1,
                  logicalLength: 1,
                ),
                Stream.value([65]),
                expectation: expectation,
              );
              await seed(competing);
              await expectLater(
                candidate.publish(),
                throwsA(
                  isA<PrivateFileException>().having(
                    (e) => e.errorCode,
                    'code',
                    AppErrorCode.workspaceRevisionConflict,
                  ),
                ),
              );
              await candidate.close();
              expect(bootstrap.value, isNull);
              expect(
                await File(
                  '${root.path}/cipher/guest.candidate.1.ucpf',
                ).exists(),
                isFalse,
              );
            } else {
              paths.onStaged = () => seed(competing);
              await expectLater(
                write('/home/$target'),
                throwsA(isA<WorkspaceException>()),
              );
              final stages = await db
                  .customSelect(
                    'SELECT COUNT(*) n FROM workspace_publication_stages',
                  )
                  .getSingle();
              expect(stages.read<int>('n'), 0);
            }
            final rows = await db
                .customSelect(
                  'SELECT path FROM workspace_files WHERE is_deleted=0',
                )
                .get();
            expect(rows.map((r) => r.read<String>('path')), [competing]);
            expect(
              logs,
              contains(contains('errorCode=workspace_revision_conflict')),
            );
          },
        );
      }
    });
  }
}
