// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final pdf in [false, true]) {
    test(
      '${pdf ? 'PDF' : 'text'} cache reports post-commit native close uncertainty and retains its original owner',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'owned-cache-close-unknown-',
        );
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        var armed = false;
        var allowKnownClose = false;
        var closeAttempts = 0;
        OwnedFileLock? nativeLock;
        final storage = WorkspaceStoragePaths(
          root,
          publicationCloser: (lock) async {
            if (armed) {
              nativeLock ??= lock;
              expect(identical(lock, nativeLock), true);
              closeAttempts++;
              // Refuse to claim a close until the fixture permits joining the
              // original descriptor. Never retry an actually failed OS close.
              if (!allowKnownClose) throw OwnedFileLockSettlementUnknown(5);
            }
            await lock.close();
          },
        );
        final files = DriftWorkspaceFileStore(
          db,
          storage,
          legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
        );
        addTearDown(() async {
          await nativeLock?.close();
          await db.close();
          await root.delete(recursive: true);
          final locks = Directory('${root.path}.publication-locks');
          if (await locks.exists()) await locks.delete(recursive: true);
        });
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
        final sentinelBefore = await files.stat(scope, sentinel);
        const text = 'actual committed source text';
        final bytes = Uint8List.fromList(
          pdf ? '%PDF-1.7\nactual source'.codeUnits : utf8.encode(text),
        );
        armed = true;
        final writing = pdf
            ? files.publishOwnedPdf(
                scope,
                bytes,
                checkCurrent: () {},
                originRunId: 1,
              )
            : files.publishOwnedText(
                scope,
                text,
                checkCurrent: () {},
                originRunId: 1,
              );
        await expectLater(
          writing,
          throwsA(isA<WorkspaceGuardedPublicationUncertain>()),
        );
        expect(closeAttempts, 1);
        expect(nativeLock?.isClosed, false);
        final committed = await (db.select(
          db.workspaceFiles,
        )..where((row) => row.path.like('.tool_results/%'))).getSingle();
        final path = WorkspacePath.parse('/chat/${committed.path}');
        expect(committed.currentRevision, 1);
        expect(committed.mimeType, pdf ? 'application/pdf' : 'text/markdown');
        expect(committed.sizeBytes, bytes.length);
        expect(await files.readBytes(scope, path), bytes);
        expect(await db.select(db.workspaceFiles).get(), hasLength(2));
        expect(await db.select(db.workspaceFileRevisions).get(), hasLength(2));
        // Commit consumed the SQL stage; the unsettled native owner remains
        // separate, and finishPublication still reaches that exact descriptor.
        expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
        await expectLater(
          storage.finishPublication(committed.storagePath),
          throwsA(isA<OwnedFileLockSettlementUnknown>()),
        );
        expect(closeAttempts, 2);
        expect(nativeLock?.isClosed, false);
        allowKnownClose = true;
        await storage.finishPublication(committed.storagePath);
        expect(closeAttempts, 3);
        expect(nativeLock?.isClosed, true);
        final after = await (db.select(
          db.workspaceFiles,
        )..where((row) => row.path.equals(committed.path))).getSingle();
        expect(after.fileUuid, committed.fileUuid);
        expect(after.currentRevision, committed.currentRevision);
        expect(after.storagePath, committed.storagePath);
        expect(after.contentHash, committed.contentHash);
        expect(await files.readBytes(scope, path), bytes);
        expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
        final blobs = await root
            .list(recursive: true)
            .where((entry) => entry is File)
            .map((entry) => entry.path)
            .toList();
        expect(blobs, hasLength(2));
        expect(blobs.every((path) => path.endsWith('.blob')), true);
        final sentinelAfter = await files.stat(scope, sentinel);
        expect(sentinelAfter?.fileUuid, sentinelBefore?.fileUuid);
        expect(sentinelAfter?.revision, sentinelBefore?.revision);
        expect(sentinelAfter?.contentHash, sentinelBefore?.contentHash);
        expect(
          await files.readBytes(scope, sentinel),
          utf8.encode('preserved'),
        );
      },
    );
  }

  test(
    'guarded write reports post-commit Stop only after original native close joins',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'guarded-publication-',
      );
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final entered = Completer<void>();
      final release = Completer<void>();
      var holdClose = false;
      OwnedFileLock? nativeLock;
      final storage = WorkspaceStoragePaths(
        root,
        publicationCloser: (lock) async {
          if (holdClose) {
            nativeLock = lock;
            entered.complete();
            await release.future;
          }
          await lock.close();
        },
      );
      final files = DriftWorkspaceFileStore(
        db,
        storage,
        legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await db.close();
        await root.delete(recursive: true);
        final locks = Directory('${root.path}.publication-locks');
        if (await locks.exists()) await locks.delete(recursive: true);
      });
      await db.customStatement(
        "INSERT INTO conversations (title) VALUES ('chat')",
      );
      const scope = WorkspaceScopeBinding(conversationId: 1);
      final sentinel = WorkspacePath.parse('/chat/sentinel.txt');
      await files.writeText(
        scope,
        sentinel,
        'preserved',
        actor: WorkspaceActor.user,
      );
      final sentinelBefore = await files.stat(scope, sentinel);
      final target = WorkspacePath.parse('/chat/guarded.txt');
      const content = 'actual committed guarded bytes';
      var stopped = false;
      var settled = false;
      holdClose = true;
      final WorkspaceGuardedFileWriter guarded = files;
      final writing = guarded.writeTextGuarded(
        scope,
        target,
        content,
        actor: WorkspaceActor.agent,
        checkCurrent: () {
          if (stopped) throw StateError('stopped');
        },
      );
      final observed = writing.then<Object?>(
        (entry) {
          settled = true;
          return entry;
        },
        onError: (Object error, StackTrace stack) {
          settled = true;
          return error;
        },
      );
      await entered.future.timeout(const Duration(seconds: 5));
      final committed = await (db.select(
        db.workspaceFiles,
      )..where((row) => row.path.equals(target.relative))).getSingle();
      expect(committed.currentRevision, 1);
      expect(committed.sizeBytes, utf8.encode(content).length);
      expect(await files.readBytes(scope, target), utf8.encode(content));
      expect(await db.select(db.workspaceFileRevisions).get(), hasLength(2));
      expect(nativeLock?.isClosed, false);
      expect(settled, false);

      stopped = true;
      await Future<void>.delayed(Duration.zero);
      expect(
        settled,
        false,
        reason: 'Stop cannot detach the original publication lock close.',
      );
      release.complete();
      expect(
        await observed.timeout(const Duration(seconds: 5)),
        isA<WorkspaceGuardedPublicationUncertain>(),
      );
      expect(nativeLock?.isClosed, true);
      final after = await (db.select(
        db.workspaceFiles,
      )..where((row) => row.path.equals(target.relative))).getSingle();
      expect(after.fileUuid, committed.fileUuid);
      expect(after.currentRevision, committed.currentRevision);
      expect(after.storagePath, committed.storagePath);
      expect(after.contentHash, committed.contentHash);
      expect(await files.readBytes(scope, target), utf8.encode(content));
      expect(await db.select(db.workspaceFiles).get(), hasLength(2));
      expect(await db.select(db.workspaceFileRevisions).get(), hasLength(2));
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      final blobs = await root
          .list(recursive: true)
          .where((entry) => entry is File)
          .map((entry) => entry.path)
          .toList();
      expect(blobs, hasLength(2));
      expect(blobs.every((path) => path.endsWith('.blob')), true);
      final sentinelAfter = await files.stat(scope, sentinel);
      expect(sentinelAfter?.fileUuid, sentinelBefore?.fileUuid);
      expect(sentinelAfter?.revision, sentinelBefore?.revision);
      expect(sentinelAfter?.contentHash, sentinelBefore?.contentHash);
      expect(await files.readBytes(scope, sentinel), utf8.encode('preserved'));
    },
  );
}
