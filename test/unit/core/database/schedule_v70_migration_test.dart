// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v70.dart';

import '../../../helpers/test_database.dart';

void main() {
  test(
    'copy-of foreign key deletion uses an index across 25 sessions and 50000 rows',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.customStatement(
        "INSERT INTO agent_sessions(id,session_uuid,kind) WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<25) SELECT x, printf('00000000-0000-0000-0000-%012d',x),'review' FROM n",
      );
      await db.customStatement(
        "INSERT INTO agent_session_messages(id,session_id,seq,role,kind,content_json,copy_of_id) WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<50000) SELECT x,(x-1)/2000+1,(x-1)%2000+1,'user','normal','[]',CASE WHEN x>1 THEN x-1 END FROM n",
      );
      final plan = await db
          .customSelect(
            'EXPLAIN QUERY PLAN DELETE FROM agent_sessions WHERE id = 1',
          )
          .get();
      // The direct FK action cascades messages; SQLite must also find every
      // copy_of_id reference without scanning all transcripts for each delete.
      final fkPlan = await db
          .customSelect(
            'EXPLAIN QUERY PLAN DELETE FROM agent_session_messages WHERE session_id = 1',
          )
          .get();
      expect(plan, isNotEmpty);
      expect(
        fkPlan.map((r) => r.read<String>('detail')).join('\n'),
        contains('idx_agent_session_messages_copy_of'),
      );
      await db.customStatement('DELETE FROM agent_sessions WHERE id = 1');
      expect(
        (await db
                .customSelect(
                  'SELECT count(*) AS n FROM agent_session_messages',
                )
                .getSingle())
            .read<int>('n'),
        48000,
      );
      expect(
        (await db
                .customSelect(
                  'SELECT copy_of_id FROM agent_session_messages WHERE id=2001',
                )
                .getSingle())
            .data['copy_of_id'],
        isNull,
      );
    },
  );

  for (final from in [68, 69]) {
    test('v$from schedule data survives the one v70 migration and reopen', () async {
      final root = await Directory('build').createTemp('schedule-v70-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/app.sqlite');
      final before = AppDatabase.forTesting(NativeDatabase(file));
      await before.customStatement(
        "INSERT INTO conversations(id,title) VALUES(1,'retained')",
      );
      await before.customStatement(
        "INSERT INTO agent_schedule_jobs(id,job_uuid,prompt,schedule_expr,schedule_kind,time_zone,conversation_id) VALUES(1,'00000000-0000-0000-0000-000000000001','retained','every 1h','interval','UTC',1)",
      );
      await before.customStatement(
        "INSERT INTO agent_schedule_occurrences(id,job_id,due_at,status) VALUES(1,1,100,'skipped'),(2,1,200,'completed')",
      );
      // Reconstruct the exact pre-v70 shape without rewriting old snapshots.
      await before.customStatement(
        'DROP TABLE IF EXISTS agent_scheduled_deliveries',
      );
      for (final name in [
        'missed_from_at',
        'missed_through_at',
        'missed_count',
      ]) {
        if (await before.columnExists('agent_schedule_occurrences', name)) {
          await before.customStatement(
            'ALTER TABLE agent_schedule_occurrences DROP COLUMN $name',
          );
        }
      }
      await before.customStatement(
        'DROP INDEX IF EXISTS idx_agent_session_messages_copy_of',
      );
      if (from == 68) {
        await before.customStatement('DROP TABLE local_file_cleanup_intents');
      }
      await before.customStatement('PRAGMA user_version = $from');
      await before.close();
      final after = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(after.close);
      expect(
        (await after.customSelect('PRAGMA user_version').getSingle()).read<int>(
          'user_version',
        ),
        AppDatabase.currentSchemaVersion,
      );
      final rows = await after
          .customSelect('SELECT * FROM agent_schedule_occurrences ORDER BY id')
          .get();
      expect(rows.map((r) => r.read<String>('status')), [
        'skipped',
        'completed',
      ]);
      expect(rows.map((r) => r.read<int>('missed_count')), [0, 0]);
      expect(
        rows.every(
          (r) =>
              r.data['missed_from_at'] == null &&
              r.data['missed_through_at'] == null,
        ),
        true,
      );
      expect(await after.tableExists('agent_scheduled_deliveries'), true);
      expect(await after.tableExists('local_file_cleanup_intents'), true);
      final fk = await after
          .customSelect('PRAGMA foreign_key_list(agent_scheduled_deliveries)')
          .get();
      expect(fk.map((r) => r.read<String>('table')).toSet(), {
        'agent_sessions',
        'agent_schedule_occurrences',
        'messages',
      });
      final originalRows = rows.map((r) => r.data).toList();
      await after.transaction(
        () => migrateToV70(after.createMigrator(), after),
      );
      expect(
        (await after
                .customSelect(
                  'SELECT * FROM agent_schedule_occurrences ORDER BY id',
                )
                .get())
            .map((r) => r.data),
        originalRows,
      );
      await after.customStatement(
        'DROP INDEX idx_agent_session_messages_copy_of',
      );
      await after.customStatement(
        'CREATE INDEX idx_agent_session_messages_copy_of ON agent_session_messages(session_id)',
      );
      await after.reconvergeCustomIndexesForTesting();
      final repaired = await after
          .customSelect('PRAGMA index_info(idx_agent_session_messages_copy_of)')
          .get();
      expect(repaired.map((r) => r.read<String>('name')), ['copy_of_id']);
      expect(
        await after.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
      final columns = await after
          .customSelect('PRAGMA table_info(agent_scheduled_deliveries)')
          .get();
      expect(columns.map((r) => r.read<String>('name')), [
        'id',
        'session_id',
        'occurrence_id',
        'message_id',
        'prompt',
        'output',
        'created_at',
        'attached_at',
      ]);
    });
  }
}
