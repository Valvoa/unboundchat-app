// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v17.dart';

class _PlanDatabase extends AppDatabase {
  _PlanDatabase() : super.forTesting(NativeDatabase.memory());
  bool inspectDeduplication = false;
  bool sawLookup = false;

  @override
  Future<void> customStatement(String statement, [List<Object?>? args]) async {
    if (inspectDeduplication &&
        statement.contains('DELETE FROM messages WHERE')) {
      final plan = await customSelect('EXPLAIN QUERY PLAN $statement').get();
      expect(
        plan.map((r) => r.read<String>('detail')).join('\n'),
        contains(
          RegExp(
            r'SEARCH m2(?: EXISTS)? USING COVERING INDEX v17_messages_sync_lookup',
          ),
        ),
      );
      sawLookup = true;
    }
    await super.customStatement(statement, args);
  }
}

void main() {
  test(
    'v17 indexes genuine pre-unique data before deduplication and relinks winners',
    () async {
      final db = _PlanDatabase();
      addTearDown(db.close);
      for (final table in [
        'folders',
        'conversations',
        'messages',
        'attachments',
      ]) {
        await db.customStatement('DROP INDEX ${table}_sync_id_unique');
      }
      await db.customStatement('DROP INDEX IF EXISTS idx_messages_sync_id');
      await db.customStatement(
        "INSERT INTO conversations(id,title) VALUES(1,'legacy')",
      );
      await db.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status,sync_id,local_revision) WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<10000) SELECT x,1,'legacy','assistant','sent',printf('sync-%d',x),1 FROM n",
      );
      await db.customStatement(
        "INSERT INTO messages(id,conversation_id,content,role,status,sync_id,local_revision) VALUES(10001,1,'higher revision','assistant','sent','sync-1',2),(10002,1,'higher id','assistant','sent','sync-2',1)",
      );
      await db.customStatement(
        "INSERT INTO attachments(message_id,file_path,file_name,type,file_size) VALUES(1,'/old/file','file','document',1),(2,'/old/file2','file2','document',2)",
      );
      db.inspectDeduplication = true;
      await db.transaction(() => migrateToV17(db.createMigrator(), db));
      expect(db.sawLookup, true);
      expect((await db.select(db.messages).get()).length, 10000);
      expect(
        (await db.select(db.attachments).get()).map((r) => r.messageId).toSet(),
        {10001, 10002},
      );
      expect(
        await db
            .customSelect(
              "SELECT name FROM sqlite_master WHERE type='index' AND name LIKE 'v17_%_sync_lookup'",
            )
            .get(),
        isEmpty,
      );
    },
  );
}
