// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/image_result.dart';

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jZ7cAAAAASUVORK5CYII=';

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Turn(this.run, this.token);
  @override
  final AgentRun run;
  @override
  final AgentRunCancellationToken token;
  @override
  WorkspaceScopeBinding get workspace =>
      const WorkspaceScopeBinding(conversationId: 1);
}

class _Kernel extends Fake implements KernelInvoker {}

class _State extends Fake implements ToolAdapterState {}

class _HeldStorage extends WorkspaceStoragePaths {
  _HeldStorage(super.root);
  final staged = Completer<void>();
  final release = Completer<void>();
  @override
  Future<String> writeUnique(String uuid, Uint8List bytes) async {
    final locator = await super.writeUnique(uuid, bytes);
    staged.complete();
    await release.future;
    return locator;
  }
}

final class _HeldSql extends QueryInterceptor {
  bool armed = false;
  bool holdCommit = false;
  bool cacheRowsWritten = false;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await executor.runInsert(statement, args);
    if (statement.startsWith('INSERT INTO "workspace_file_revisions"')) {
      cacheRowsWritten = true;
    }
    if (armed &&
        !holdCommit &&
        statement.startsWith('INSERT INTO "workspace_file_revisions"')) {
      armed = false;
      entered.complete();
      await release.future;
    }
    return result;
  }

  @override
  Future<void> commitTransaction(TransactionExecutor inner) async {
    if (armed && holdCommit && cacheRowsWritten) {
      armed = false;
      entered.complete();
      await release.future;
    }
    await inner.send();
  }
}

void main() {
  late AppDatabase db;
  late _HeldSql held;
  late Directory root;
  late _Turn turn;
  late DriftWorkspaceFileStore store;

  setUp(() async {
    held = _HeldSql();
    db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(held));
    addTearDown(db.close);
    await db.customStatement(
      "INSERT INTO conversations (title) VALUES ('fixture')",
    );
    await db.customStatement(
      "INSERT INTO agent_runs (conversation_id,title,query,status) VALUES (1,'fixture','fixture','running')",
    );
    final run = await db.select(db.agentRuns).getSingle();
    turn = _Turn(
      run,
      AgentRunCancellationToken(runId: run.id, syncId: 'fixture'),
    );
    root = await Directory.systemTemp.createTemp('image-publication-fixture-');
    addTearDown(() => root.delete(recursive: true));
    store = DriftWorkspaceFileStore(
      db,
      WorkspaceStoragePaths(root),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
    );
  });

  Future<ToolExecutionOutcome> publish([String id = 'collision']) =>
      imageToolOutcome(
        ToolInvocationContext(
          toolCallId: id,
          toolName: 'vision_analyze',
          arguments: const {},
          rawArguments: '{}',
          turn: turn,
          kernel: _Kernel(),
          state: _State(),
        ),
        KernelInvocationResult(
          kernelName: 'v2_vision_analyze_url',
          result: AgentCapabilityResult.ok(
            const {},
            imageAttachments: const [
              AgentCapabilityImageAttachment(
                base64Data: _png,
                mimeType: 'image/png',
                fileName: 'fixture.png',
              ),
            ],
          ),
          purity: AgentCapabilityPurity.pureRead,
          dispatched: true,
        ),
        () => store,
      );

  test(
    'Stop during real blob staging publishes no image row or late success',
    () async {
      final storage = _HeldStorage(root);
      store = DriftWorkspaceFileStore(
        db,
        storage,
        legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
      );
      final outcome = publish().then<Object>(
        (value) => value,
        onError: (Object error) => error,
      );
      try {
        await storage.staged.future.timeout(const Duration(seconds: 2));
        turn.token.cancel();
        storage.release.complete();
        final result = await outcome.timeout(const Duration(seconds: 2));
        expect(result, isA<AgentRunCancelledException>());
        expect(await db.select(db.workspaceFiles).get(), isEmpty);
        expect(await db.select(db.workspaceFileRevisions).get(), isEmpty);
        expect(
          root
              .listSync(recursive: true)
              .whereType<File>()
              .where((file) => file.path.endsWith('.blob')),
          isEmpty,
        );
      } finally {
        if (!storage.release.isCompleted) storage.release.complete();
        await outcome;
      }
    },
  );

  for (final afterAdmission in [false, true]) {
    test(
      afterAdmission
          ? 'Stop after SQL admission retains real commit until settlement without late success'
          : 'Stop inside SQL before admission rolls back image rows and blob',
      () async {
        held.holdCommit = afterAdmission;
        held.armed = true;
        var settled = false;
        final outcome = publish().then<Object>(
          (value) {
            settled = true;
            return value;
          },
          onError: (Object error) {
            settled = true;
            return error;
          },
        );
        try {
          await held.entered.future.timeout(const Duration(seconds: 2));
          turn.token.cancel();
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(settled, isFalse, reason: 'Actual SQL owner remains held.');
          held.release.complete();
          expect(
            await outcome.timeout(const Duration(seconds: 2)),
            isA<AgentRunCancelledException>(),
          );
          final rows = await db.select(db.workspaceFiles).get();
          expect(rows, hasLength(afterAdmission ? 1 : 0));
          expect(
            await db.select(db.workspaceFileRevisions).get(),
            hasLength(afterAdmission ? 1 : 0),
          );
          expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
          expect(
            root
                .listSync(recursive: true)
                .whereType<File>()
                .where((file) => file.path.endsWith('.blob')),
            hasLength(afterAdmission ? 1 : 0),
          );
          if (afterAdmission) {
            expect(
              await store.readBytes(
                turn.workspace,
                WorkspacePath.parse('/chat/${rows.single.path}'),
              ),
              base64Decode(_png),
            );
          }
        } finally {
          if (!held.release.isCompleted) held.release.complete();
          await outcome;
        }
      },
    );
  }

  test(
    'image publication preserves an existing user edited cache path',
    () async {
      final path = WorkspacePath.parse('/chat/.images/collision-0.png');
      final original = Uint8List.fromList([9, 8, 7]);
      final entry = await store.writeBytes(
        turn.workspace,
        path,
        original,
        mimeType: 'image/png',
        actor: WorkspaceActor.user,
      );
      final result = await publish();
      expect(result.images.single.file.path, isNot(path));
      expect(await store.readBytes(turn.workspace, path), original);
      expect(
        (await store.stat(turn.workspace, path))!.revision,
        entry.revision,
      );
      expect(
        await store.readBytes(turn.workspace, result.images.single.file.path),
        base64Decode(_png),
      );
    },
  );

  test(
    'reused tool call IDs retain distinct immutable image references',
    () async {
      final first = await publish();
      final second = await publish();
      expect(
        first.images.single.file.fileUuid,
        isNot(second.images.single.file.fileUuid),
      );
      expect(first.images.single.file.revision, 1);
      expect(second.images.single.file.revision, 1);
      expect(
        await store.readBytes(turn.workspace, first.images.single.file.path),
        base64Decode(_png),
      );
    },
  );
}
