// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/tool_data_repository.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/test_database.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  late AppDatabase db;
  late ToolDataRepository repo;

  setUp(() {
    db = createTestDatabase();
    // No sync queue manager needed for tests
    repo = ToolDataRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('ToolDataRepository', () {
    group('createRecord', () {
      test('stores and returns a ToolDataData with syncId', () async {
        final conv = await insertTestConversation(db);

        final record = await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'title': 'My Note'},
        );

        expect(record.id, isPositive);
        expect(record.conversationId, conv.id);
        expect(record.category, 'note');
        expect(record.syncId, isNotNull);
        expect(record.syncId, isNotEmpty);
        expect(record.isDeleted, false);
      });

      test('sets correct category and tags (JSON encoded)', () async {
        final conv = await insertTestConversation(db);

        final record = await repo.createRecord(
          conversationId: conv.id,
          category: 'expense',
          data: {'amount': 42.5},
          tags: ['food', 'lunch'],
        );

        expect(record.category, 'expense');
        expect(record.tags, isNotNull);
        final decodedTags = jsonDecode(record.tags!) as List<dynamic>;
        expect(decodedTags, ['food', 'lunch']);

        final decodedData = jsonDecode(record.data) as Map<String, dynamic>;
        expect(decodedData['amount'], 42.5);
      });

      test('creates records with unique syncIds', () async {
        final conv = await insertTestConversation(db);

        final r1 = await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'n': 1},
        );
        final r2 = await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'n': 2},
        );

        expect(r1.syncId, isNot(r2.syncId));
      });
    });

    group('queryRecords', () {
      test('returns records for conversation', () async {
        final conv = await insertTestConversation(db);

        await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'n': 1},
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'task',
          data: {'n': 2},
        );

        final results = await repo.queryRecords(conv.id);
        expect(results, hasLength(2));
      });

      test('filters by category', () async {
        final conv = await insertTestConversation(db);

        await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'n': 1},
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'task',
          data: {'n': 2},
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'n': 3},
        );

        final notes = await repo.queryRecords(conv.id, category: 'note');
        expect(notes, hasLength(2));
        expect(notes.every((r) => r.category == 'note'), isTrue);
      });

      test('filters by tags', () async {
        final conv = await insertTestConversation(db);

        await repo.createRecord(
          conversationId: conv.id,
          category: 'expense',
          data: {'amount': 10},
          tags: ['food', 'lunch'],
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'expense',
          data: {'amount': 20},
          tags: ['transport'],
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'expense',
          data: {'amount': 30},
          tags: ['food', 'dinner'],
        );

        final foodExpenses = await repo.queryRecords(
          conv.id,
          category: 'expense',
          tags: ['food'],
        );
        expect(foodExpenses, hasLength(2));
      });

      test('excludes soft-deleted records', () async {
        final conv = await insertTestConversation(db);

        final record = await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'n': 1},
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'n': 2},
        );

        await repo.deleteRecord(record.id);

        final results = await repo.queryRecords(conv.id);
        expect(results, hasLength(1));
      });

      test('respects limit', () async {
        final conv = await insertTestConversation(db);

        for (int i = 0; i < 5; i++) {
          await repo.createRecord(
            conversationId: conv.id,
            category: 'note',
            data: {'n': i},
          );
        }

        final results = await repo.queryRecords(conv.id, limit: 3);
        expect(results, hasLength(3));
      });

      test('does not return records from other conversations', () async {
        final conv1 = await insertTestConversation(db, title: 'Conv 1');
        final conv2 = await insertTestConversation(db, title: 'Conv 2');

        await repo.createRecord(
          conversationId: conv1.id,
          category: 'note',
          data: {'n': 1},
        );
        await repo.createRecord(
          conversationId: conv2.id,
          category: 'note',
          data: {'n': 2},
        );

        final results = await repo.queryRecords(conv1.id);
        expect(results, hasLength(1));
      });
    });

    group('updateRecord', () {
      test('changes data field', () async {
        final conv = await insertTestConversation(db);
        final record = await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'title': 'Old'},
        );

        final success = await repo.updateRecord(record.id, {'title': 'New'});

        expect(success, isTrue);

        final results = await repo.queryRecords(conv.id);
        expect(results, hasLength(1));
        final updatedData =
            jsonDecode(results.first.data) as Map<String, dynamic>;
        expect(updatedData['title'], 'New');
      });

      test('returns false for non-existent id', () async {
        final success = await repo.updateRecord(99999, {'title': 'Nope'});
        expect(success, isFalse);
      });

      test('returns false for soft-deleted record', () async {
        final conv = await insertTestConversation(db);
        final record = await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'title': 'Will be deleted'},
        );

        await repo.deleteRecord(record.id);

        final success = await repo.updateRecord(record.id, {
          'title': 'Too late',
        });
        expect(success, isFalse);
      });
    });

    group('updateRecordBySyncId', () {
      test('updates by syncId', () async {
        final conv = await insertTestConversation(db);
        final record = await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'title': 'Original'},
        );

        final success = await repo.updateRecordBySyncId(record.syncId!, {
          'title': 'Updated via syncId',
        });

        expect(success, isTrue);

        final results = await repo.queryRecords(conv.id);
        final updatedData =
            jsonDecode(results.first.data) as Map<String, dynamic>;
        expect(updatedData['title'], 'Updated via syncId');
      });

      test('returns false for non-existent syncId', () async {
        final success = await repo.updateRecordBySyncId('nonexistent-sync-id', {
          'title': 'Nope',
        });
        expect(success, isFalse);
      });
    });

    group('deleteRecord', () {
      test('soft-deletes (isDeleted=true, still in DB)', () async {
        final conv = await insertTestConversation(db);
        final record = await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'title': 'To delete'},
        );

        final success = await repo.deleteRecord(record.id);
        expect(success, isTrue);

        // Not returned by queryRecords (excludes deleted)
        final queryResults = await repo.queryRecords(conv.id);
        expect(queryResults, isEmpty);

        // But still physically in the database
        final allRows = await db.select(db.toolData).get();
        expect(allRows.any((r) => r.id == record.id && r.isDeleted), isTrue);
      });

      test(
        'hard-deletes an edited never-synced create and its queue row',
        () async {
          final conv = await insertTestConversation(db);
          final manager = SyncQueueManager(db);
          final syncingRepo = ToolDataRepository(db, manager);
          final record = await syncingRepo.createRecord(
            conversationId: conv.id,
            category: 'note',
            data: {'title': 'Never uploaded'},
          );
          expect(
            await syncingRepo.updateRecord(record.id, {
              'title': 'Edited before upload',
            }),
            isTrue,
          );
          expect(
            (await db.select(db.syncQueue).get()).single.operation,
            SyncOperation.create,
          );

          expect(await syncingRepo.deleteRecord(record.id), isTrue);
          expect(await db.select(db.toolData).get(), isEmpty);
          expect(await db.select(db.syncQueue).get(), isEmpty);
        },
      );

      test('tombstones a create after a server write was attempted', () async {
        final conv = await insertTestConversation(db);
        final manager = SyncQueueManager(db);
        final syncingRepo = ToolDataRepository(db, manager);
        final record = await syncingRepo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'title': 'Upload outcome unknown'},
        );
        final create = (await db.select(db.syncQueue).get()).single;
        expect(await manager.claimForProcessing(create), isNotNull);

        expect(await syncingRepo.deleteRecord(record.id), isTrue);

        final tombstone = (await db.select(db.toolData).get()).single;
        expect(tombstone.isDeleted, isTrue);
        final queued = (await db.select(db.syncQueue).get()).single;
        expect(queued.operation, SyncOperation.delete);
        expect(queued.hasAttemptedWrite, isTrue);
      });
    });

    group('deleteRecordBySyncId', () {
      test('soft-deletes by syncId', () async {
        final conv = await insertTestConversation(db);
        final record = await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'title': 'To delete'},
        );

        final success = await repo.deleteRecordBySyncId(record.syncId!);
        expect(success, isTrue);

        final queryResults = await repo.queryRecords(conv.id);
        expect(queryResults, isEmpty);
      });

      test('hard-deletes a queued create when addressed by sync ID', () async {
        final conv = await insertTestConversation(db);
        final manager = SyncQueueManager(db);
        final syncingRepo = ToolDataRepository(db, manager);
        final record = await syncingRepo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'title': 'Never uploaded'},
        );

        expect(await syncingRepo.deleteRecordBySyncId(record.syncId!), isTrue);
        expect(await db.select(db.toolData).get(), isEmpty);
        expect(await db.select(db.syncQueue).get(), isEmpty);
      });

      test('returns false for non-existent syncId', () async {
        final success = await repo.deleteRecordBySyncId('nonexistent-sync-id');
        expect(success, isFalse);
      });
    });

    group('deleteAllForConversation', () {
      test('soft-deletes all records for a conversation', () async {
        final conv = await insertTestConversation(db);

        await repo.createRecord(
          conversationId: conv.id,
          category: 'note',
          data: {'n': 1},
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'task',
          data: {'n': 2},
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'expense',
          data: {'n': 3},
        );

        await repo.deleteAllForConversation(conv.id);

        final queryResults = await repo.queryRecords(conv.id);
        expect(queryResults, isEmpty);

        // All still in DB but marked deleted
        final allRows = await (db.select(
          db.toolData,
        )..where((t) => t.conversationId.equals(conv.id))).get();
        expect(allRows, hasLength(3));
        expect(allRows.every((r) => r.isDeleted), isTrue);
      });
    });

    group('aggregate', () {
      test('sum operation', () async {
        final conv = await insertTestConversation(db);

        await repo.createRecord(
          conversationId: conv.id,
          category: 'expense',
          data: {'amount': 10.0, 'item': 'coffee'},
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'expense',
          data: {'amount': 25.0, 'item': 'lunch'},
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'expense',
          data: {'amount': 15.0, 'item': 'snack'},
        );

        final result = await repo.aggregate(
          conversationId: conv.id,
          category: 'expense',
          field: 'amount',
          operation: 'sum',
        );

        expect(result['result'], 50.0);
        expect(result['operation'], 'sum');
        expect(result['field'], 'amount');
        expect(result['count'], 3);
      });

      test('avg operation', () async {
        final conv = await insertTestConversation(db);

        await repo.createRecord(
          conversationId: conv.id,
          category: 'expense',
          data: {'amount': 10.0},
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'expense',
          data: {'amount': 20.0},
        );
        await repo.createRecord(
          conversationId: conv.id,
          category: 'expense',
          data: {'amount': 30.0},
        );

        final result = await repo.aggregate(
          conversationId: conv.id,
          category: 'expense',
          field: 'amount',
          operation: 'avg',
        );

        expect(result['result'], 20.0);
        expect(result['count'], 3);
      });

      test('returns 0 for empty result', () async {
        final conv = await insertTestConversation(db);

        final result = await repo.aggregate(
          conversationId: conv.id,
          category: 'expense',
          field: 'amount',
          operation: 'sum',
        );

        expect(result['result'], 0);
        expect(result['count'], 0);
      });
    });
  });
}
