// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/revisions/data/providers/revision_compare_provider.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';

final class _HeldRevisionStore extends DriftWorkspaceFileStore {
  _HeldRevisionStore(super.db, super.storage, {required super.legacyProjects});
  Future<void> Function()? afterRead;
  @override
  Future<Uint8List> readRevision(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    int revision,
  ) async {
    final bytes = await super.readRevision(scope, path, revision);
    final hook = afterRead;
    afterRead = null;
    await hook?.call();
    return bytes;
  }
}

void main() {
  const scope = WorkspaceScopeBinding();
  final path = WorkspacePath.parse('/home/compare.txt');
  late AppDatabase db;
  late Directory root;
  late _HeldRevisionStore store;
  late RevisionCompareController controller;
  late RevisionCompareTarget target;
  var ownerCurrent = true;
  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    root = await Directory.systemTemp.createTemp('workspace-compare-');
    final storage = WorkspaceStoragePaths(root);
    final projects = ProjectRepository(
      db,
      workspaceStorage: () async => storage,
    );
    store = _HeldRevisionStore(
      db,
      storage,
      legacyProjects: LegacyProjectMountBackend(projects),
    );
    final first = await store.writeText(
      scope,
      path,
      'before\nshared',
      actor: WorkspaceActor.user,
    );
    await store.writeText(
      scope,
      path,
      'after\nshared',
      actor: WorkspaceActor.user,
    );
    ownerCurrent = true;
    target = RevisionCompareTarget.workspace(
      identity: const LocalDataIdentity.guest(),
      generation: 0,
      scope: scope,
      path: path,
      fileUuid: first.fileUuid,
    );
    controller = RevisionCompareController(
      projectRepository: projects,
      workspaceRepository: AgentWorkspaceRepository(db),
      documentService: const AgentDocumentService(),
      workspaceStore: () async => store,
      workspaceOwnerIsCurrent: (value) => ownerCurrent && value == target,
    );
  });
  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });
  Future<RevisionCompareResult> compare() =>
      controller.compare(target: target, baseRevision: 1, targetRevision: 2);

  test(
    'workspace comparison reads real immutable versions and bounded diff',
    () async {
      expect(
        (await controller.revisions(target)).map((r) => r.revisionNumber),
        [1, 2],
      );
      final result = await compare();
      expect(result.status, RevisionCompareStatus.changed);
      expect(result.insertedLineCount, 1);
      expect(result.deletedLineCount, 1);
    },
  );
  test(
    'workspace comparison rejects same-path new file lifetime after first read',
    () async {
      store.afterRead = () async {
        await store.delete(scope, path, actor: WorkspaceActor.user);
        final replacement = await store.writeText(
          scope,
          path,
          'replacement',
          actor: WorkspaceActor.user,
        );
        expect(replacement.fileUuid, isNot(target.fileUuid));
      };
      expect((await compare()).status, RevisionCompareStatus.unavailable);
      expect((await store.readText(scope, path)).text, 'replacement');
    },
  );
  test(
    'workspace comparison rejects owner graph change during actual read',
    () async {
      store.afterRead = () async {
        ownerCurrent = false;
      };
      expect((await compare()).status, RevisionCompareStatus.unavailable);
      expect(await controller.revisions(target), isEmpty);
    },
  );
  test('workspace comparison refuses missing immutable version', () async {
    final result = await controller.compare(
      target: target,
      baseRevision: 1,
      targetRevision: 99,
    );
    expect(result.status, RevisionCompareStatus.unavailable);
  });
  test(
    'workspace comparison detects modified historical bytes against retained digest',
    () async {
      final revision = await (db.select(
        db.workspaceFileRevisions,
      )..where((r) => r.revisionNumber.equals(1))).getSingle();
      await File(
        store.storage.absolute(revision.storagePath),
      ).writeAsString('tampered bytes');
      expect((await compare()).status, RevisionCompareStatus.unavailable);
    },
  );
}
