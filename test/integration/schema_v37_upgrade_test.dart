// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

/// Real upgrade-path test for migration v37 (P97).
void main() {
  late Directory tempDir;
  late File dbFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('v37_upgrade_test');
    dbFile = File('${tempDir.path}/upgrade.sqlite');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  Future<List<String>> agentRunColumns(AppDatabase db) async {
    final rows = await db
        .customSelect("SELECT name FROM pragma_table_info('agent_runs')")
        .get();
    return rows.map((row) => row.read<String>('name')).toList();
  }

  test('v36 -> v37 adds parent_run_id and preserves agent runs', () async {
    var db = AppDatabase.forTesting(NativeDatabase(dbFile));
    final runId = await db
        .into(db.agentRuns)
        .insert(
          AgentRunsCompanion.insert(
            title: 'Existing run',
            query: 'Existing query',
            status: AgentRunStatus.completed,
          ),
        );

    // Rebuild just agent_runs to its v36 shape. SQLite will not reliably
    // DROP a column that owns an inline foreign-key clause on every supported
    // engine version, so derive the fixture DDL from the real current table.
    final schemaRow = await db
        .customSelect(
          "SELECT sql FROM sqlite_master WHERE type = 'table' "
          "AND name = 'agent_runs'",
        )
        .getSingle();
    final currentSql = schemaRow.read<String>('sql');
    final withoutParent = currentSql.replaceFirst(
      RegExp(
        r',\s*"?parent_run_id"?\s+INTEGER\b.*?'
        r'(?=,\s*"?conversation_id"?)',
        caseSensitive: false,
      ),
      '',
    );
    expect(withoutParent, isNot(contains('parent_run_id')));
    final v36Sql = withoutParent.replaceFirst(
      RegExp(
        r'CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?"?agent_runs"?',
        caseSensitive: false,
      ),
      'CREATE TABLE agent_runs_v36',
    );
    const v36Columns =
        'id, conversation_id, assistant_message_id, title, query, run_type, '
        'status, progress_label, result_markdown, error_message, metadata, '
        'created_at, updated_at, completed_at, sync_id, local_revision, '
        'pending_sync, is_deleted';
    await db.customStatement('PRAGMA foreign_keys = OFF');
    await db.customStatement(v36Sql);
    await db.customStatement(
      'INSERT INTO agent_runs_v36 ($v36Columns) '
      'SELECT $v36Columns FROM agent_runs',
    );
    await db.customStatement('DROP TABLE agent_runs');
    await db.customStatement('ALTER TABLE agent_runs_v36 RENAME TO agent_runs');
    await db.customStatement('PRAGMA user_version = 36');
    await db.close();

    db = AppDatabase.forTesting(NativeDatabase(dbFile));
    expect(await agentRunColumns(db), contains('parent_run_id'));
    final existing = await (db.select(
      db.agentRuns,
    )..where((table) => table.id.equals(runId))).getSingle();
    expect(existing.title, 'Existing run');
    expect(existing.query, 'Existing query');
    expect(existing.parentRunId, isNull);

    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), db.schemaVersion);
    await db.close();
  });
}
