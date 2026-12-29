// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:drift/drift.dart' show Uint8List;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart'
    show WorkspaceException;
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

final class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
  @override
  Future<String?> getApplicationDocumentsPath() async => root.path;
}

final class _MaintenanceHooks extends Fake implements LocalDataPartitionHooks {
  @override
  Future<void> cancelChatStreamingIfActive() async {}
  @override
  Future<void> cancelAgentRunsIfActive() async {}
  @override
  Future<void> quiesceBackupsIfActive() async {}
  @override
  Future<void> quiesceSyncIfActive() async {}
  @override
  Future<void> closeDatabaseIfActive() async {}
  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const identity = LocalDataIdentity.guest();
  const scope = WorkspaceScopeBinding();
  final path = WorkspacePath.parse('/home/proof.csv');
  late Directory temporary;
  late Directory platformRoot;
  late AppDatabase db;
  late PathProviderPlatform previousPaths;
  late LocalDataWorkAdmissionBarrier admission;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('trusted-root-');
    final real = Directory(p.join(temporary.path, 'real'));
    await real.create();
    await Directory(p.join(real.path, 'app_root')).create();
    final link = Link(p.join(temporary.path, 'link'));
    await link.create(real.path);
    platformRoot = Directory(p.join(link.path, 'app_root'));
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(platformRoot);
    AppDirectories.clearCache();
    db = AppDatabase.forTesting(NativeDatabase.memory());
    admission = LocalDataWorkAdmissionBarrier(identity);
  });

  tearDown(() async {
    await admission.closeAndWait();
    await db.close();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previousPaths;
    await temporary.delete(recursive: true);
  });

  Future<WorkspaceStoragePaths> storage() =>
      WorkspaceStoragePaths.forIdentity(identity, admission: admission);

  DriftWorkspaceFileStore store(WorkspaceStoragePaths paths) =>
      DriftWorkspaceFileStore(
        db,
        paths,
        legacyProjects: LegacyProjectMountBackend(
          ProjectRepository(db, workspaceStorage: () async => paths),
        ),
      );

  test(
    'publication and real lock work below a linked platform ancestor',
    () async {
      final paths = await storage();
      final files = store(paths);
      await files.writeText(
        scope,
        path,
        'name,value\nproof,1\n',
        actor: WorkspaceActor.user,
      );
      expect(
        await files.readBytes(scope, path),
        'name,value\nproof,1\n'.codeUnits,
      );
      final app = await AppDirectories.getAppDataDirectory();
      expect(app.path, platformRoot.path);
      final lock = await AppDirectories.getWorkspacePublicationLockFile(
        identity: identity,
        stripe: 0,
      );
      expect(p.isWithin(await app.resolveSymbolicLinks(), lock.path), isTrue);
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
    },
  );

  test(
    'a publication refused above app storage retries with the right boundary',
    () async {
      final old = WorkspaceStoragePaths(
        Directory(p.join(platformRoot.path, 'workspace_v2', 'guest')),
        identity: identity,
        admission: admission,
        isolatedRoot: false,
        // Models the old walk beyond the platform root. The real canonical
        // lock succeeds first; storage then sees the linked system ancestor.
        trustedAppDataRoot: temporary,
      );
      await expectLater(
        store(
          old,
        ).writeText(scope, path, 'retry', actor: WorkspaceActor.migration),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'workspace_publication_path_invalid',
          ),
        ),
      );
      expect(await db.select(db.workspaceFiles).get(), isEmpty);
      expect(
        (await db.select(db.workspacePublicationStages).getSingle()).phase,
        'cleanupPending',
      );
      final repaired = await storage();
      final owner = ProviderContainer(
        overrides: [
          localDataPartitionHooksProvider.overrideWithValue(
            _MaintenanceHooks(),
          ),
        ],
      );
      try {
        final recovery = await owner
            .read(localDataPartitionControllerProvider.notifier)
            .runQuiescentMaintenance(
              expectedIdentity: identity,
              isCurrent: () => true,
              mutate: () async {},
              finalize: () => repaired.recoverPublicationStages(database: db),
            );
        expect(recovery.success, isTrue);
        expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      } finally {
        owner.dispose();
      }
      final files = store(repaired);
      await files.writeText(
        scope,
        path,
        'retry',
        actor: WorkspaceActor.migration,
      );
      expect(await files.readBytes(scope, path), 'retry'.codeUnits);
      expect(await db.select(db.workspaceFiles).get(), hasLength(1));
    },
  );

  test(
    'publication never checks system parents above the trusted app root',
    () async {
      final files = store(await storage());
      await IOOverrides.runZoned(
        () async {
          await files.writeText(
            scope,
            path,
            'bounded',
            actor: WorkspaceActor.user,
          );
          expect(await files.readBytes(scope, path), 'bounded'.codeUnits);
        },
        fseGetType: (name, links) => p.equals(name, temporary.path)
            ? Future.value(FileSystemEntityType.link)
            : Zone.root.run(
                () => FileSystemEntity.type(name, followLinks: links),
              ),
      );
    },
  );

  for (final folder in ['workspace_publication_locks', 'workspace_v2']) {
    test('a linked $folder below the app root is rejected', () async {
      final app = await AppDirectories.getAppDataDirectory();
      final outside = Directory(p.join(temporary.path, 'outside'));
      await outside.create();
      final protected = File(p.join(outside.path, 'keep.txt'));
      await protected.writeAsString('outside bytes');
      await Link(p.join(app.path, folder)).create(outside.path);
      await expectLater(
        store(
          await storage(),
        ).writeText(scope, path, 'blocked', actor: WorkspaceActor.user),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'workspace_publication_path_invalid',
          ),
        ),
      );
      expect(await protected.readAsString(), 'outside bytes');
      expect(await outside.list(recursive: true).toList(), hasLength(1));
      expect(await db.select(db.workspaceFiles).get(), isEmpty);
    });
  }

  test(
    'a linked project vault cannot create account folders outside the root',
    () async {
      final account = LocalDataIdentity.authenticated('synthetic-owner');
      final accountDb = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: account,
      );
      final accountAdmission = LocalDataWorkAdmissionBarrier(account);
      try {
        final paths = await WorkspaceStoragePaths.forIdentity(
          account,
          admission: accountAdmission,
        );
        paths.bindPublicationDatabase(accountDb);
        final app = await AppDirectories.getAppDataDirectory();
        final outside = Directory(p.join(temporary.path, 'outside'));
        await outside.create();
        final protected = File(p.join(outside.path, 'keep.txt'));
        await protected.writeAsString('outside bytes');
        await Link(p.join(app.path, 'project_vaults')).create(outside.path);
        await expectLater(
          paths.writeOwnedProject(
            rootId: '1',
            fileUuid: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
            bytes: [1, 2, 3],
            extension: 'csv',
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              'workspace_publication_path_invalid',
            ),
          ),
        );
        expect(await protected.readAsString(), 'outside bytes');
        expect(await outside.list(recursive: true).toList(), hasLength(1));
      } finally {
        await accountAdmission.closeAndWait();
        await accountDb.close();
      }
    },
  );

  test(
    'a linked immutable candidate is rejected without changing outside bytes',
    () async {
      const uuid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
      const stage = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
      final app = await AppDirectories.getAppDataDirectory();
      final paths = WorkspaceStoragePaths(
        Directory(p.join(await app.resolveSymbolicLinks(), 'workspace')),
        publicationStageUuid: () => stage,
      )..bindPublicationDatabase(db);
      final outside = File(p.join(temporary.path, 'outside.txt'));
      await outside.writeAsString('outside bytes');
      final candidate = Link(paths.absolute('$uuid/pulled-$stage.blob'));
      await candidate.parent.create(recursive: true);
      await candidate.create(outside.path);
      await expectLater(
        paths.writeOwnedUnique(uuid, Uint8List.fromList([1, 2, 3])),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'workspace_publication_path_invalid',
          ),
        ),
      );
      expect(await outside.readAsString(), 'outside bytes');
      expect(await candidate.exists(), isTrue);
      expect(
        (await db.select(db.workspacePublicationStages).getSingle()).phase,
        'cleanupPending',
      );
    },
  );

  test(
    'cleanup refuses a candidate replaced by a link and retains its debt',
    () async {
      final paths = await storage();
      paths.bindPublicationDatabase(db);
      final locator = await paths.writeOwnedUnique(
        'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
        Uint8List.fromList([1, 2, 3]),
      );
      final candidate = File(paths.absolute(locator));
      final outside = File(p.join(temporary.path, 'outside.txt'));
      await outside.writeAsString('outside bytes');
      await candidate.delete();
      final link = Link(candidate.path);
      await link.create(outside.path);
      await paths.rejectPublication(locator);
      expect(await outside.readAsString(), 'outside bytes');
      expect(await link.exists(), isTrue);
      expect(
        (await db.select(db.workspacePublicationStages).getSingle()).phase,
        'cleanupPending',
      );
      await link.delete();
      final owner = ProviderContainer(
        overrides: [
          localDataPartitionHooksProvider.overrideWithValue(
            _MaintenanceHooks(),
          ),
        ],
      );
      try {
        final recovery = await WorkspaceStoragePaths.forIdentity(identity);
        final result = await owner
            .read(localDataPartitionControllerProvider.notifier)
            .runQuiescentMaintenance(
              expectedIdentity: identity,
              isCurrent: () => true,
              mutate: () async {},
              finalize: () => recovery.recoverPublicationStages(database: db),
            );
        expect(result.success, isTrue);
        expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
        expect(await outside.readAsString(), 'outside bytes');
      } finally {
        owner.dispose();
      }
    },
  );

  test(
    'legacy paths keep platform spelling and reject links below the root',
    () async {
      final paths = await storage();
      final vault = await AppDirectories.getProjectVaultsDirectory(
        identity: identity,
      );
      final source = File(p.join(vault.path, 'owned', 'source.txt'));
      await source.parent.create();
      await source.writeAsString('legacy bytes');
      final alias = p.join(
        platformRoot.path,
        'project_vaults',
        'owned',
        'source.txt',
      );
      final validated = await paths.validatedLegacyPath(
        source: alias,
        allowedRoot: vault,
        identity: identity,
      );
      expect(validated, source.path);
      expect(await File(validated).readAsString(), 'legacy bytes');

      final outside = File(p.join(temporary.path, 'outside.txt'));
      await outside.writeAsString('outside bytes');
      final linked = Link(p.join(source.parent.path, 'linked.txt'));
      await linked.create(outside.path);
      await expectLater(
        paths.validatedLegacyPath(
          source: p.join(
            platformRoot.path,
            'project_vaults',
            'owned',
            'linked.txt',
          ),
          allowedRoot: vault,
          identity: identity,
        ),
        throwsA(
          isA<WorkspaceException>().having(
            (e) => e.errorCode,
            'errorCode',
            AppErrorCode.workspacePathInvalid,
          ),
        ),
      );
      await expectLater(
        paths.validatedLegacyPath(
          source: outside.path,
          allowedRoot: temporary,
          identity: identity,
        ),
        throwsA(
          isA<WorkspaceException>().having(
            (e) => e.errorCode,
            'errorCode',
            AppErrorCode.workspacePathInvalid,
          ),
        ),
      );
      expect(await outside.readAsString(), 'outside bytes');
    },
  );
}
