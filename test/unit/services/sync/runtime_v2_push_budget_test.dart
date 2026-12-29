// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/sync/runtime_v2_sync_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_pipeline/cursor_manager.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';

final class _Context extends Fake implements SyncCiphertextContext {}

final class _PushReads extends QueryInterceptor {
  int taskRows = 0;
  int taskIdentityRows = 0;
  int parentQueries = 0;
  int largestTaskRead = 0;
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    final sql = statement.toLowerCase();
    if (sql.contains('tasks')) {
      if (rows.isNotEmpty &&
          rows.every(
            (row) => row.length == 1 && row.containsKey('tasks.sync_id'),
          )) {
        taskIdentityRows += rows.length;
      } else {
        taskRows += rows.length;
      }
      if (rows.length > largestTaskRead) largestTaskRead = rows.length;
    }
    if (sql.contains('conversations')) parentQueries++;
    return rows;
  }
}

void main() {
  setUpAll(() {
    registerFallbackValue(_Context());
    registerFallbackValue(<String, Object?>{});
  });

  test(
    'runtime push pages past missing parents and retains its initial horizon',
    () async {
      const owner = 'bounded-runtime-page-owner';
      final reads = _PushReads();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(reads),
        localDataIdentity: LocalDataIdentity.authenticated(owner),
      );
      final root = await Directory.systemTemp.createTemp('runtime-push-pages-');
      try {
        await db.customStatement(
          "INSERT INTO conversations (id, title) VALUES (2, 'unpublished parent')",
        );
        await db.batch((batch) {
          batch.insertAll(db.tasks, [
            for (var i = 0; i < 205; i++)
              TasksCompanion.insert(
                taskUuid:
                    '40000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
                title: 'page task $i',
                pendingSync: const Value(true),
                sourceConversationId: i < 100
                    ? const Value(2)
                    : const Value.absent(),
              ),
          ]);
        });
        final encryption = MockSyncEncryptionService();
        when(() => encryption.authorizedWriteFormat).thenReturn(3);
        var publications = 0;
        when(
          () => encryption.encryptJson(any(), context: any(named: 'context')),
        ).thenAnswer((_) async {
          if (publications++ == 0) {
            await db
                .into(db.tasks)
                .insert(
                  TasksCompanion.insert(
                    taskUuid: '50000000-0000-4000-8000-000000000001',
                    title: 'inserted after snapshot',
                    pendingSync: const Value(true),
                  ),
                );
          }
          return EncryptedSyncData(
            encryptedContent: 'v3:bounded-fixture',
            nonce: 'nonce',
          );
        });
        final server = FakeSyncServer.entitled();
        final adapter = FakeSupabaseAdapter(server.newClient(userId: owner));
        final sync = RuntimeV2SyncService(
          db: db,
          encryption: encryption,
          supabase: adapter,
          ownershipGuard: SyncIdentityGuard(
            identity: db.localDataIdentity,
            currentSupabaseUserId: () => owner,
          ),
          cursors: CursorManager(db),
          storedResetGeneration: () async => 0,
          blobStore: adapter.createPresignedS3BlobStore(),
          workspaceStorage: WorkspaceStoragePaths(root),
        );
        reads.largestTaskRead = 0;
        final first = await sync.pushPhase(RuntimeV2SyncPhase.dependents);
        expect(first.changedCount, 105);
        expect(first.deferredCount, 100);
        expect(first.failedCount, 0);
        expect(publications, 105);
        expect(reads.largestTaskRead, lessThanOrEqualTo(100));
        final late =
            await (db.select(db.tasks)..where(
                  (t) =>
                      t.taskUuid.equals('50000000-0000-4000-8000-000000000001'),
                ))
                .getSingle();
        expect(late.pendingSync, isTrue);
        final second = await sync.pushPhase(RuntimeV2SyncPhase.dependents);
        expect(second.changedCount, 1);
        expect(second.deferredCount, 100);
        expect(second.failedCount, 0);
        expect(publications, 106);
      } finally {
        await db.close();
        await root.delete(recursive: true);
      }
    },
  );

  for (final count in [100, 1000, 10000]) {
    test(
      'runtime push budget captures bounded task page and parents from $count pending rows',
      () async {
        const owner = 'bounded-runtime-push-owner';
        String? session = owner;
        final reads = _PushReads();
        final db = AppDatabase.forTesting(
          NativeDatabase.memory().interceptWith(reads),
          localDataIdentity: LocalDataIdentity.authenticated(owner),
        );
        final root = await Directory.systemTemp.createTemp(
          'runtime-push-budget-',
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        Future<void>? completion;
        Object? completionError;
        try {
          await db.customStatement(
            "INSERT INTO conversations (id, title, sync_id) VALUES (1, 'parent', '10000000-0000-4000-8000-000000000001')",
          );
          await db.batch((batch) {
            batch.insertAll(db.tasks, [
              for (var i = 0; i < count; i++)
                TasksCompanion.insert(
                  taskUuid:
                      '20000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
                  title: 'pending task $i',
                  sourceConversationId: const Value(1),
                  pendingSync: const Value(true),
                ),
            ]);
          });
          reads.taskRows = 0;
          reads.taskIdentityRows = 0;
          reads.parentQueries = 0;
          final encryption = MockSyncEncryptionService();
          when(() => encryption.authorizedWriteFormat).thenReturn(3);
          when(
            () => encryption.encryptJson(any(), context: any(named: 'context')),
          ).thenAnswer((_) async {
            if (!entered.isCompleted) entered.complete();
            await release.future;
            return EncryptedSyncData(
              encryptedContent: 'v3:bounded-fixture',
              nonce: 'nonce',
            );
          });
          final server = FakeSyncServer.entitled();
          final adapter = FakeSupabaseAdapter(server.newClient(userId: owner));
          final sync = RuntimeV2SyncService(
            db: db,
            encryption: encryption,
            supabase: adapter,
            ownershipGuard: SyncIdentityGuard(
              identity: db.localDataIdentity,
              currentSupabaseUserId: () => session,
            ),
            cursors: CursorManager(db),
            storedResetGeneration: () async => 0,
            blobStore: adapter.createPresignedS3BlobStore(),
            workspaceStorage: WorkspaceStoragePaths(root),
          );
          // Observe failure before holding the first actual encryption await.
          completion = sync
              .pushPhase(RuntimeV2SyncPhase.dependents)
              .then<void>(
                (_) {},
                onError: (Object error, StackTrace stack) {
                  completionError = error;
                },
              );
          await entered.future.timeout(const Duration(seconds: 10));
          final tasksAtFirstPublication = reads.taskRows;
          final identitiesAtFirstPublication = reads.taskIdentityRows;
          final parentsAtFirstPublication = reads.parentQueries;
          printOnFailure(
            'runtime push budget pending=$count '
            'capturedTaskRows=$tasksAtFirstPublication '
            'identityOnlyRows=$identitiesAtFirstPublication '
            'parentQueries=$parentsAtFirstPublication',
          );
          // Stop actual publication through the normal captured ownership guard,
          // then join it; never leave a failed test draining 10,000 fake writes.
          session = null;
          release.complete();
          await completion;
          expect(completionError, isA<SyncOwnershipException>());
          expect(tasksAtFirstPublication, lessThanOrEqualTo(101));
          // Eight independently admitted owners may probe eight identities;
          // none may hydrate another full task or another pending page.
          expect(identitiesAtFirstPublication, inInclusiveRange(1, 8));
          expect(reads.largestTaskRead, lessThanOrEqualTo(100));
          expect(parentsAtFirstPublication, lessThanOrEqualTo(4));
        } finally {
          session = null;
          if (!release.isCompleted) release.complete();
          await completion;
          await db.close();
          await root.delete(recursive: true);
        }
      },
    );
  }
}
