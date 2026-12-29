// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show ConversationKind, SyncOperation;
import 'package:unboundchat/features/folders/data/repositories/folder_repository.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/test_database.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  late AppDatabase db;
  late FolderRepositoryImpl repo;

  setUp(() {
    db = createTestDatabase();
    // No sync queue manager for unit tests — tests pure DB logic
    repo = FolderRepositoryImpl(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('FolderRepository', () {
    // ============ create and read ============
    group('create and read', () {
      test('createFolder returns folder with id and name', () async {
        final folder = await repo.createFolder(name: 'Work');
        expect(folder.id, greaterThan(0));
        expect(folder.name, 'Work');
        expect(folder.isDeleted, isFalse);
      });

      test('createFolder with icon stores emoji', () async {
        final folder = await repo.createFolder(
          name: 'Gaming',
          icon: '\u{1F3AE}',
        );
        expect(folder.icon, '\u{1F3AE}');
      });

      test('getFolderById returns created folder', () async {
        final created = await repo.createFolder(name: 'Findable');
        final found = await repo.getFolderById(created.id);
        expect(found, isNotNull);
        expect(found!.name, 'Findable');
      });

      test('getFolderById returns null for missing id', () async {
        final found = await repo.getFolderById(99999);
        expect(found, isNull);
      });

      test('getAllFolders orders by name alphabetically', () async {
        await repo.createFolder(name: 'Zebra');
        await repo.createFolder(name: 'Apple');
        await repo.createFolder(name: 'Mango');

        final folders = await repo.getAllFolders();
        expect(folders.map((f) => f.name).toList(), [
          'Apple',
          'Mango',
          'Zebra',
        ]);
      });
    });

    // ============ update ============
    group('update', () {
      test('updateFolder changes name', () async {
        final folder = await repo.createFolder(name: 'Old Name');
        final updated = await repo.updateFolder(
          id: folder.id,
          name: 'New Name',
        );
        expect(updated.name, 'New Name');
      });

      test('updateFolder increments localRevision', () async {
        final folder = await repo.createFolder(name: 'Versioned');
        final revBefore = folder.localRevision;

        await repo.updateFolder(id: folder.id, name: 'Updated');

        final found = await repo.getFolderById(folder.id);
        expect(found!.localRevision, revBefore + 1);
      });
    });

    // ============ delete ============
    group('delete', () {
      test('deleteFolder hard-deletes an unsynced local folder', () async {
        final folder = await repo.createFolder(name: 'Doomed');
        final result = await repo.deleteFolder(folder.id);
        expect(result, isTrue);

        expect(await repo.getAllFolders(), isEmpty);
        expect(await repo.getFolderById(folder.id), isNull);
      });

      test(
        'deleteFolder clears folderId on associated conversations',
        () async {
          final folder = await repo.createFolder(name: 'Parent');
          final conv = await insertTestConversation(
            db,
            title: 'Child',
            folderId: folder.id,
          );

          await repo.deleteFolder(folder.id);

          final updated = await (db.select(
            db.conversations,
          )..where((t) => t.id.equals(conv.id))).getSingle();
          expect(updated.folderId, isNull);
          expect(updated.pendingSync, isTrue);
        },
      );

      test('deleteFolder returns false for nonexistent folder', () async {
        final result = await repo.deleteFolder(99999);
        expect(result, isFalse);
      });

      for (final mode in ['unqueued', 'queued', 'synced folder']) {
        test('deleteFolder preserves a local tombstone ($mode)', () async {
          final queue = mode == 'unqueued' ? null : SyncQueueManager(db);
          final repository = FolderRepositoryImpl(db, queue);
          final folder = await repository.createFolder(name: 'Parent');
          if (mode == 'synced folder') {
            await (db.update(db.folders)
                  ..where((row) => row.id.equals(folder.id)))
                .write(const FoldersCompanion(syncId: Value('folder-sync-id')));
            await queue!.removeForEntity(
              entityType: 'folder',
              entityId: folder.id,
            );
          }
          final conversation = await insertTestConversation(
            db,
            folderId: folder.id,
            syncId: 'conversation-sync-id',
            isDeleted: true,
          );
          await (db.update(
            db.conversations,
          )..where((row) => row.id.equals(conversation.id))).write(
            ConversationsCompanion(
              pendingSync: Value(queue != null),
              localRevision: const Value(7),
            ),
          );
          await queue?.enqueue(
            entityType: 'conversation',
            entityId: conversation.id,
            syncId: conversation.syncId,
            operation: SyncOperation.delete,
          );
          final before = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(conversation.id))).getSingle();
          final queuedBefore = await (db.select(
            db.syncQueue,
          )..where((row) => row.entityType.equals('conversation'))).get();

          expect(await repository.deleteFolder(folder.id), isTrue);

          final after = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(conversation.id))).getSingle();
          expect(after, before.copyWith(folderId: const Value(null)));
          expect(
            await (db.select(
              db.syncQueue,
            )..where((row) => row.entityType.equals('conversation'))).get(),
            queuedBefore,
          );
          final storedFolder = await repository.getFolderById(folder.id);
          if (mode == 'synced folder') {
            expect(storedFolder!.isDeleted, isTrue);
          } else {
            expect(storedFolder, isNull);
          }
        });
      }

      test(
        'deleteFolder only detaches a bookmarked Hermes row locally',
        () async {
          // A queue-backed repository, or the sync_queue assertion below is
          // vacuous: the default `repo` has no SyncQueueManager at all.
          final queue = SyncQueueManager(db);
          final repo = FolderRepositoryImpl(db, queue);
          final folder = await repo.createFolder(name: 'Old cloud folder');
          final hermes = await insertTestConversation(
            db,
            title: 'Hermes',
            folderId: folder.id,
          );
          await (db.update(
            db.conversations,
          )..where((row) => row.id.equals(hermes.id))).write(
            const ConversationsCompanion(
              kind: Value(ConversationKind.hermesRelay),
              isBookmarked: Value(true),
            ),
          );

          await repo.deleteFolder(folder.id);

          final stored = await (db.select(
            db.conversations,
          )..where((row) => row.id.equals(hermes.id))).getSingle();
          expect(stored.folderId, isNull);
          expect(stored.isBookmarked, isTrue);
          expect(stored.pendingSync, isFalse);
          expect(stored.localRevision, 0);
          expect(
            (await db.select(db.syncQueue).get()).where(
              (entry) => entry.entityType == 'conversation',
            ),
            isEmpty,
          );
        },
      );

      test('deleteFolder detaches a tombstoned Hermes row', () async {
        final folder = await repo.createFolder(name: 'Old Hermes folder');
        final hermes = await insertTestConversation(
          db,
          title: 'Deleted Hermes',
          folderId: folder.id,
        );
        await (db.update(
          db.conversations,
        )..where((row) => row.id.equals(hermes.id))).write(
          const ConversationsCompanion(
            kind: Value(ConversationKind.hermesRelay),
            isDeleted: Value(true),
          ),
        );

        expect(await repo.deleteFolder(folder.id), isTrue);

        final stored = await (db.select(
          db.conversations,
        )..where((row) => row.id.equals(hermes.id))).getSingle();
        expect(stored.folderId, isNull);
        expect(stored.isDeleted, isTrue);
        expect(stored.pendingSync, isFalse);
        expect(stored.localRevision, 0);
        expect(await repo.getFolderById(folder.id), isNull);
      });
    });

    // ============ conversation count ============
    group('conversation count', () {
      test('getConversationCount returns 0 for empty folder', () async {
        final folder = await repo.createFolder(name: 'Empty');
        final count = await repo.getConversationCount(folder.id);
        expect(count, 0);
      });

      test('getConversationCount returns correct count after adding '
          'conversations', () async {
        final folder = await repo.createFolder(name: 'Busy');
        await insertTestConversation(db, title: 'Chat 1', folderId: folder.id);
        await insertTestConversation(db, title: 'Chat 2', folderId: folder.id);
        await insertTestConversation(db, title: 'Chat 3', folderId: folder.id);

        final count = await repo.getConversationCount(folder.id);
        expect(count, 3);
      });
    });

    // ============ watch streams ============
    group('watch streams', () {
      test('watchAllFolders emits current state immediately', () async {
        await repo.createFolder(name: 'Stream Test');

        final first = await repo.watchAllFolders().first;
        expect(first, hasLength(1));
        expect(first.first.name, 'Stream Test');
      });

      test('watchConversationCount emits current count', () async {
        final folder = await repo.createFolder(name: 'Counted');
        await insertTestConversation(db, title: 'One', folderId: folder.id);

        final count = await repo.watchConversationCount(folder.id).first;
        expect(count, 1);
      });
    });
  });
}
