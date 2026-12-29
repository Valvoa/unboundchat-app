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
  for (final textCache in [false, true]) {
    for (final holdCommit in [false, true]) {
      test(
        '${textCache ? "text" : "PDF"}: ${holdCommit ? "Stop after SQL admission retains actual commit ownership until settlement" : "Stop during real SQL transaction rolls back before publication admission"}',
        () async {
          final held = _HeldSql()..holdCommit = holdCommit;
          final db = AppDatabase.forTesting(
            NativeDatabase.memory().interceptWith(held),
          );
          addTearDown(db.close);
          final root = await Directory.systemTemp.createTemp(
            'owned-pdf-publication-',
          );
          addTearDown(() => root.delete(recursive: true));
          final storage = WorkspaceStoragePaths(root);
          final files = DriftWorkspaceFileStore(
            db,
            storage,
            legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
          );
          await db.customStatement(
            "INSERT INTO conversations (title) VALUES ('chat')",
          );
          await db.customStatement(
            "INSERT INTO agent_runs (conversation_id,title,query,status) VALUES (1,'run','query','running')",
          );
          const scope = WorkspaceScopeBinding(conversationId: 1);
          final sentinel = WorkspacePath.parse('/chat/sentinel.txt');
          await files.writeText(
            scope,
            sentinel,
            'preserved',
            actor: WorkspaceActor.user,
          );
          var stopped = false;
          var settled = false;
          held.cacheRowsWritten = false;
          held.armed = true;
          void checkCurrent() {
            if (stopped) throw StateError('stopped');
          }

          final writing = textCache
              ? files.publishOwnedText(
                  scope,
                  'source text',
                  originRunId: 1,
                  checkCurrent: checkCurrent,
                )
              : files.publishOwnedPdf(
                  scope,
                  Uint8List.fromList('%PDF-1.7\nsource'.codeUnits),
                  originRunId: 1,
                  checkCurrent: checkCurrent,
                );
          unawaited(
            writing.then<void>(
              (_) {
                settled = true;
              },
              onError: (Object error, StackTrace stack) {
                settled = true;
              },
            ),
          );
          await held.entered.future.timeout(const Duration(seconds: 5));
          stopped = true;
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(
            settled,
            false,
            reason: 'The real SQL effect must retain its owner while held.',
          );
          held.release.complete();
          if (holdCommit) {
            final cache = await writing;
            expect(
              cache.path.display,
              startsWith('/chat/.tool_results/${textCache ? 'page-' : 'pdf-'}'),
            );
            expect(
              await files.readBytes(scope, cache.path),
              (textCache ? 'source text' : '%PDF-1.7\nsource').codeUnits,
            );
            expect(cache.revision, 1);
          } else {
            await expectLater(writing, throwsStateError);
            expect(
              (await files.list(
                scope,
                WorkspacePath.parse('/chat'),
                recursive: true,
              )).map((e) => e.path.display),
              [sentinel.display],
            );
          }
          expect(await files.readBytes(scope, sentinel), 'preserved'.codeUnits);
          expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
          expect(
            await db.select(db.workspaceFiles).get(),
            hasLength(holdCommit ? 2 : 1),
          );
          expect(
            await db.select(db.workspaceFileRevisions).get(),
            hasLength(holdCommit ? 2 : 1),
          );
          expect(
            await root.list(recursive: true).where((f) => f is File).length,
            holdCommit ? 2 : 1,
          );
        },
      );
    }
  }
}
