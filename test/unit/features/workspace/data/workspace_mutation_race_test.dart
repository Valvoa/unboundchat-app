// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../../../helpers/test_database.dart';
import '../../../../helpers/service_failure_logs.dart';

class _RacingStore extends DriftWorkspaceFileStore {
  _RacingStore(super.db, super.storage, {required super.legacyProjects});
  Future<void> Function()? beforeWrite;
  Object? deleteError;

  @override
  Future<bool> delete(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
  }) {
    if (deleteError case final error?) return Future.error(error);
    return super.delete(scope, path, actor: actor, expectation: expectation);
  }

  @override
  Future<WorkspaceEntry> writeBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    Uint8List bytes, {
    required String mimeType,
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    int? originRunId,
    void Function()? beforePublication,
  }) async {
    final race = beforeWrite;
    beforeWrite = null;
    await race?.call();
    return super.writeBytes(
      scope,
      path,
      bytes,
      mimeType: mimeType,
      actor: actor,
      expectation: expectation,
      expectedRevision: expectedRevision,
      originRunId: originRunId,
      beforePublication: beforePublication,
    );
  }
}

void main() {
  const scope = WorkspaceScopeBinding(conversationId: 1);
  const actor = WorkspaceActor.user;
  final from = WorkspacePath.parse('/chat/report.txt');
  final to = WorkspacePath.parse('/home/report.txt');
  final conflict = isA<WorkspaceException>().having(
    (error) => error.errorCode,
    'code',
    AppErrorCode.workspaceRevisionConflict,
  );
  late DriftWorkspaceFileStore store;
  late _RacingStore racing;
  late Directory root;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement("INSERT INTO conversations(title) VALUES('chat')");
    root = await Directory('build').createTemp('workspace-mutation-');
    addTearDown(() => root.delete(recursive: true));
    final storage = WorkspaceStoragePaths(root);
    final legacy = LegacyProjectMountBackend(
      ProjectRepository(db, workspaceStorage: () async => storage),
    );
    store = DriftWorkspaceFileStore(db, storage, legacyProjects: legacy);
    racing = _RacingStore(db, storage, legacyProjects: legacy);
    await store.writeText(scope, from, 'selected bytes', actor: actor);
  });

  for (final replace in [false, true]) {
    test(
      'cross-mount move preserves ${replace ? 'replacement' : 'updated'} source',
      () async {
        final logs = captureServiceFailureLogs();
        racing.beforeWrite = () async {
          if (replace) await store.delete(scope, from, actor: actor);
          await store.writeText(scope, from, 'new bytes', actor: actor);
        };
        await expectLater(
          racing.move(scope, from, to, actor: actor),
          throwsA(
            isA<WorkspaceMoveIncomplete>().having(
              (error) => error.destination.path,
              'committed copy',
              to,
            ),
          ),
        );
        expect(await store.readBytes(scope, from), 'new bytes'.codeUnits);
        expect(await store.readBytes(scope, to), 'selected bytes'.codeUnits);
        expect(
          await store.db.select(store.db.workspacePublicationStages).get(),
          isEmpty,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=agent.workspace_file_mutation.degraded'),
              contains('reason=move_copy_only'),
              contains('errorCode=workspace_revision_conflict'),
            ),
          ),
        );
      },
    );
  }

  test(
    'move preserves unknown source deletion outcome and committed destination',
    () async {
      final logs = captureServiceFailureLogs();
      final unknown = TimeoutException('synthetic_delete_timeout');
      racing.deleteError = unknown;
      await expectLater(
        racing.move(scope, from, to, actor: actor),
        throwsA(same(unknown)),
      );
      expect(await store.readBytes(scope, to), 'selected bytes'.codeUnits);
      expect(
        logs,
        contains(
          allOf(
            contains('reason=move_source_unsettled'),
            contains('phase=destination_committed'),
            contains('errorCode=operation_timed_out'),
          ),
        ),
      );
    },
  );

  test('copy refuses a destination created after availability check', () async {
    racing.beforeWrite = () =>
        store.writeText(scope, to, 'competitor', actor: actor);
    await expectLater(
      racing.copy(scope, from, to, actor: actor),
      throwsA(conflict),
    );
    expect(await store.readBytes(scope, to), 'competitor'.codeUnits);
    expect((await store.revisions(scope, to)), hasLength(1));
    expect(
      await store.db.select(store.db.workspacePublicationStages).get(),
      isEmpty,
    );
  });

  test(
    'uniquified import retries a destination race without replacing bytes',
    () async {
      final logs = captureServiceFailureLogs();
      final source = await File(
        '${root.path}/input.txt',
      ).writeAsString('imported');
      racing.beforeWrite = () =>
          store.writeText(scope, to, 'competitor', actor: actor);
      final imported = await racing.importFile(
        scope,
        to,
        source.absolute.path,
        mimeType: 'text/plain',
        actor: actor,
      );
      expect(imported.path.display, '/home/report (1).txt');
      expect(await store.readBytes(scope, to), 'competitor'.codeUnits);
      expect(await store.readBytes(scope, imported.path), 'imported'.codeUnits);
      expect(
        logs,
        contains(
          allOf(
            contains('event=agent.workspace_file_mutation.degraded'),
            contains('reason=import_name_retry'),
            contains('errorCode=workspace_revision_conflict'),
          ),
        ),
      );
    },
  );

  test('explicit non-uniquified import still overwrites', () async {
    final source = await File(
      '${root.path}/input.txt',
    ).writeAsString('imported');
    await store.writeText(scope, to, 'old', actor: actor);
    final imported = await racing.importFile(
      scope,
      to,
      source.absolute.path,
      mimeType: 'text/plain',
      actor: actor,
      uniquify: false,
    );
    expect(imported.path, to);
    expect(imported.revision, 2);
    expect(await store.readBytes(scope, to), 'imported'.codeUnits);
  });
}
