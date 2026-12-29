// SPDX-License-Identifier: MIT
part of 'sync_queue_manager_test.dart';

class _PopulationQueries extends QueryInterceptor {
  final selects = <String>[];
  int transactions = 0;
  @override
  TransactionExecutor beginTransaction(QueryExecutor parent) {
    transactions++;
    return super.beginTransaction(parent);
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    selects.add(statement);
    return executor.runSelect(statement, args);
  }
}

void _registerInitialPopulationRegressions() {
  test(
    'chunk6 initial population pages metadata and preserves existing claims and holds',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final manager = SyncQueueManager(db);
      final parent = await insertTestConversation(db);
      // Cross multiple pages with large bodies; the interceptor observes actual
      // database work rather than depending on wall-clock timings.
      for (var i = 0; i < 513; i++) {
        await insertTestMessage(
          db,
          conversationId: parent.id,
          content: 'x' * 4096,
        );
      }
      await manager.enqueueMessage(
        messageId: 1,
        operation: SyncOperation.create,
      );
      final attempted = (await db.select(db.syncQueue).get()).single;
      await manager.claimForProcessing(attempted);
      await manager.enqueueMessage(
        messageId: 2,
        operation: SyncOperation.update,
      );
      final held = (await db.select(db.syncQueue).get()).last;
      await manager.markRevisionConflictFailed(held.id);
      final before = await db.select(db.syncQueue).get();
      final queries = _PopulationQueries();
      final count = await db.runWithInterceptor(
        manager.enqueueAllForInitialSync,
        interceptor: queries,
      );
      expect(count, 512); // Parent plus 511 new messages.
      final queue = await db.select(db.syncQueue).get();
      expect(queue, hasLength(514));
      for (final existing in before) {
        expect(queue.singleWhere((item) => item.id == existing.id), existing);
      }
      expect(queries.transactions, lessThan(15));
      final messageReads = queries.selects
          .where((sql) => sql.contains('FROM "messages"'))
          .toList();
      expect(messageReads, isNotEmpty);
      expect(
        messageReads.every(
          (sql) =>
              sql.contains('LIMIT') &&
              !sql.contains('"content"') &&
              !sql.contains('SELECT *'),
        ),
        isTrue,
      );
      expect(queries.selects.length, lessThan(60));
      expect(await manager.enqueueAllForInitialSync(), 0);
      final pending = await manager.getPendingOperations(limit: 600);
      expect(pending.first.entityType, 'conversation');
    },
  );
}
