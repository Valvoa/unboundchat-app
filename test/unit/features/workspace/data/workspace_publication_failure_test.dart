// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

void main() {
  const scope = WorkspaceScopeBinding();
  const actor = WorkspaceActor.user;
  final path = WorkspacePath.parse('/home/owned.md');

  DriftWorkspaceFileStore store(
    AppDatabase db,
    WorkspaceStoragePaths storage,
  ) => DriftWorkspaceFileStore(
    db,
    storage,
    legacyProjects: LegacyProjectMountBackend(
      ProjectRepository(db, workspaceStorage: () async => storage),
    ),
  );

  test(
    'workspace publication rollback discards only unreferenced candidate bytes',
    () async {
      final failure = _RevisionFailure();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(failure),
      );
      addTearDown(db.close);
      final root = await Directory.systemTemp.createTemp(
        'workspace-publication-',
      );
      addTearDown(() => root.delete(recursive: true));
      final storage = WorkspaceStoragePaths(root);
      final files = store(db, storage);
      await files.writeText(scope, path, 'original', actor: actor);
      final original = await db.select(db.workspaceFiles).getSingle();
      failure.armed = true;
      await expectLater(
        files.writeText(scope, path, 'rejected', actor: actor),
        throwsA(same(failure.error)),
      );
      expect(failure.attempts, 1);
      expect(await files.readBytes(scope, path), 'original'.codeUnits);
      expect(await db.select(db.workspaceFiles).getSingle(), original);
      expect(await db.select(db.workspaceFileRevisions).get(), hasLength(1));
      final native = await root
          .list(recursive: true)
          .where((e) => e is File)
          .toList();
      expect(native.map((file) => file.path), [
        storage.absolute(original.storagePath),
      ]);
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      await files.writeText(scope, path, 'retry', actor: actor);
      expect(await files.readBytes(scope, path), 'retry'.codeUnits);
    },
  );

  test(
    'workspace staging flush does not hold unrelated SQL ownership',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final root = await Directory.systemTemp.createTemp(
        'workspace-publication-',
      );
      addTearDown(() => root.delete(recursive: true));
      final storage = _HeldBytes(root);
      final writing = store(
        db,
        storage,
      ).writeText(scope, path, 'staged', actor: actor);
      var readFinished = false;
      Future<void>? reading;
      try {
        await storage.entered.future.timeout(const Duration(seconds: 5));
        reading = () async {
          await db.select(db.tasks).get();
          readFinished = true;
        }();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(
          readFinished,
          isTrue,
          reason: 'Native flush must run before the metadata transaction',
        );
      } finally {
        if (!storage.release.isCompleted) storage.release.complete();
        await writing;
        await reading;
      }
    },
  );
}

final class _RevisionFailure extends QueryInterceptor {
  bool armed = false;
  int attempts = 0;
  final error = StateError('synthetic_revision_publication_failure');

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (armed &&
        statement.startsWith('INSERT INTO "workspace_file_revisions"')) {
      armed = false;
      attempts++;
      throw error;
    }
    return executor.runInsert(statement, args);
  }
}

final class _HeldBytes extends WorkspaceStoragePaths {
  _HeldBytes(super.root);
  final entered = Completer<void>();
  final release = Completer<void>();

  Future<String> hold(Future<String> Function() write) async {
    final result = await write();
    entered.complete();
    await release.future;
    return result;
  }

  @override
  Future<String> writeAtomic(String uuid, int revision, Uint8List bytes) =>
      hold(() => super.writeAtomic(uuid, revision, bytes));

  @override
  Future<String> writeUnique(String uuid, Uint8List bytes) =>
      hold(() => super.writeUnique(uuid, bytes));
}
