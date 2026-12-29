// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/conversation_child_cleanup.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v57.dart';

import '../../../helpers/test_database.dart';

const _newTables = [
  'agent_sessions',
  'agent_session_messages',
  'agent_skills',
  'agent_skill_files',
  'agent_skill_versions',
  'agent_learning_jobs',
  'tasks',
  'workspace_files',
  'workspace_file_revisions',
  'agent_schedule_jobs',
  'agent_schedule_occurrences',
  'app_data_migrations',
];

Future<int> _count(AppDatabase db, String table) async =>
    (await db.customSelect('SELECT count(*) AS n FROM $table').getSingle())
        .read<int>('n');

Future<void> _seed(AppDatabase db) async {
  await db.customStatement("INSERT INTO conversations (title) VALUES ('chat')");
  await db.customStatement("INSERT INTO projects (name) VALUES ('project')");
  await db.customStatement(
    "INSERT INTO agent_runs (conversation_id,title,query,status) "
    "VALUES (1,'run','query','completed')",
  );
  await db.customStatement(
    "INSERT INTO agent_sessions (session_uuid,kind,conversation_id) "
    "VALUES ('11111111-1111-4111-8111-111111111111','chat',1)",
  );
  await db.customStatement(
    "INSERT INTO agent_session_messages "
    "(session_id,seq,role,kind,content_json) "
    "VALUES (1,1,'user','normal','[]')",
  );
  await db.customStatement(
    "INSERT INTO agent_sessions (session_uuid,kind,parent_session_id) "
    "VALUES ('99999999-9999-4999-8999-999999999999','child',1)",
  );
  await db.customStatement(
    "INSERT INTO agent_session_messages "
    "(session_id,seq,role,kind,content_json) "
    "VALUES (2,1,'assistant','normal','[]')",
  );
  await db.customStatement(
    "INSERT INTO agent_learning_jobs (job_uuid,kind,status,conversation_id) "
    "VALUES ('22222222-2222-4222-8222-222222222222','memoryReview','pending',1)",
  );
  await db.customStatement(
    "INSERT INTO agent_skills "
    "(name,description,frontmatter_json,body,provenance,content_hash,created_by,updated_by) "
    "VALUES ('skill','description','{}','body','user',?,'user','user')",
    ['a' * 64],
  );
  await db.customStatement(
    "INSERT INTO agent_skill_files "
    "(skill_id,path,kind,content,size_bytes,content_hash) "
    "VALUES (1,'references/a.md','references','body',4,?)",
    ['b' * 64],
  );
  await db.customStatement(
    "INSERT INTO agent_skill_versions "
    "(skill_id,version_number,snapshot_json,actor,reason) "
    "VALUES (1,1,'{}','user','user_edit')",
  );
  await db.customStatement(
    "INSERT INTO tasks (task_uuid,title,source_conversation_id) "
    "VALUES ('33333333-3333-4333-8333-333333333333','task',1)",
  );
  await db.customStatement(
    "INSERT INTO workspace_files "
    "(file_uuid,scope,conversation_id,path,name,kind,size_bytes,storage_path,origin) "
    "VALUES ('44444444-4444-4444-8444-444444444444','chat',1,'a.txt','a.txt','document',1,'stored','user')",
  );
  await db.customStatement(
    "INSERT INTO workspace_file_revisions "
    "(file_id,revision_number,storage_path,size_bytes,actor) "
    "VALUES (1,1,'stored',1,'user')",
  );
  await db.customStatement(
    "INSERT INTO agent_schedule_jobs "
    "(job_uuid,prompt,schedule_expr,schedule_kind,time_zone,conversation_id) "
    "VALUES ('55555555-5555-4555-8555-555555555555','prompt','1h','interval','UTC',1)",
  );
  await db.customStatement(
    "INSERT INTO agent_schedule_occurrences (job_id,due_at,status) "
    "VALUES (1,1,'due')",
  );
  await db.customStatement(
    "INSERT INTO app_data_migrations (migration_key,status) "
    "VALUES ('seed','completed')",
  );
}

void main() {
  test(
    'fresh v57 has every table, column, index and clean foreign keys',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      expect(db.schemaVersion, AppDatabase.currentSchemaVersion);
      for (final table in _newTables) {
        expect(await db.tableExists(table), isTrue, reason: table);
      }
      expect(await db.columnExists('projects', 'legacy_folder_id'), isTrue);
      expect(await db.columnExists('system_prompts', 'hidden_at'), isTrue);
      final rows = await db
          .customSelect("SELECT name FROM sqlite_master WHERE type='index'")
          .get();
      final names = rows.map((row) => row.read<String>('name')).toSet();
      expect(
        names,
        containsAll([
          'agent_sessions_chat_unique',
          'agent_skills_name_unique',
          'workspace_files_path_unique',
          'projects_legacy_folder_unique',
        ]),
      );
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    },
  );

  test('v56 to v57 preserves existing agent rows and can rerun', () async {
    final root = await Directory.systemTemp.createTemp('agent-v57-');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/fixture.sqlite');
    final old = AppDatabase.forTesting(NativeDatabase(file));
    await old.customStatement(
      "INSERT INTO conversations (title) VALUES ('chat')",
    );
    await old.customStatement(
      "INSERT INTO agent_runs (conversation_id,title,query,status) "
      "VALUES (1,'run','query','completed')",
    );
    await old.customStatement(
      "INSERT INTO agent_run_steps (run_id,step_index,title,status) "
      "VALUES (1,0,'step','completed')",
    );
    await old.customStatement(
      "INSERT INTO agent_permission_pauses "
      "(run_id,account_namespace,capability,arguments_json,arguments_digest,"
      "payload_digest,permission_category,deadline_micros,step_id,tool_call_id) "
      "VALUES (1,'guest','tool','{}','args','payload','read',1,1,'call')",
    );
    await old.customStatement(
      "INSERT INTO agent_workspace_files "
      "(run_id,file_path,file_name,kind,file_size) "
      "VALUES (1,'stored','file','document',1)",
    );
    await old.customStatement(
      "INSERT INTO agent_artifact_revisions "
      "(workspace_file_id,run_id,revision_number,file_path,file_size) "
      "VALUES (1,1,1,'stored',1)",
    );
    await old.customStatement(
      "INSERT INTO agent_run_sources (run_id,source_kind) "
      "VALUES (1,'web')",
    );
    await old.customStatement(
      "INSERT INTO agent_skill_recipes (name,body_markdown) "
      "VALUES ('recipe','body')",
    );
    await old.customStatement(
      "INSERT INTO agent_memories (memory_uuid,type,title,summary,scope) "
      "VALUES ('memory','record','title','summary','global')",
    );
    await old.close();

    final raw = sqlite.sqlite3.open(file.path);
    raw.execute('PRAGMA foreign_keys=OFF');
    for (final table in _newTables.reversed) {
      raw.execute('DROP TABLE $table');
    }
    raw.execute('DROP INDEX projects_legacy_folder_unique');
    raw.execute('ALTER TABLE projects DROP COLUMN legacy_folder_id');
    raw.execute('ALTER TABLE system_prompts DROP COLUMN hidden_at');
    raw.execute('PRAGMA user_version=56');
    raw.close();

    final db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(db.close);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      AppDatabase.currentSchemaVersion,
    );
    for (final table in _newTables) {
      expect(await db.tableExists(table), isTrue, reason: table);
    }
    for (final table in [
      'agent_runs',
      'agent_permission_pauses',
      'agent_run_steps',
      'agent_workspace_files',
      'agent_artifact_revisions',
      'agent_run_sources',
      'agent_skill_recipes',
      'agent_memories',
    ]) {
      expect(await _count(db, table), 1, reason: table);
    }
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    await migrateToV57(db.createMigrator(), db);
    expect(await _count(db, 'agent_runs'), 1);
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  });

  test('CHECKs reject invalid session messages and workspace scopes', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    await _seed(db);
    for (final sql in [
      "UPDATE agent_session_messages SET seq=0 WHERE id=1",
      "UPDATE agent_session_messages SET role='bad' WHERE id=1",
      "UPDATE agent_session_messages SET kind='bad' WHERE id=1",
      "UPDATE agent_session_messages SET effect='bad' WHERE id=1",
      "UPDATE agent_session_messages SET role='tool' WHERE id=1",
      "UPDATE agent_session_messages SET role='notice' WHERE id=1",
      "UPDATE agent_session_messages SET kind='notice' WHERE id=1",
      "UPDATE agent_sessions SET kind='bad' WHERE id=1",
      "UPDATE agent_sessions SET conversation_id=NULL WHERE id=1",
      "UPDATE agent_sessions SET compression_count=-1 WHERE id=1",
      "UPDATE agent_skills SET provenance='bad' WHERE id=1",
      "UPDATE agent_skills SET state='bad' WHERE id=1",
      "UPDATE agent_skills SET name='BAD' WHERE id=1",
      "UPDATE agent_skill_files SET kind='bad' WHERE id=1",
      "UPDATE agent_skill_files SET size_bytes=1048577 WHERE id=1",
      "UPDATE agent_skill_versions SET reason='bad' WHERE id=1",
      "UPDATE agent_learning_jobs SET kind='bad' WHERE id=1",
      "UPDATE agent_learning_jobs SET attempts=-1 WHERE id=1",
      "UPDATE workspace_files SET scope='bad' WHERE id=1",
      "UPDATE workspace_files SET scope='project' WHERE id=1",
      "UPDATE workspace_files SET kind='bad' WHERE id=1",
      "UPDATE workspace_files SET origin='bad' WHERE id=1",
      "UPDATE workspace_files SET path='/absolute' WHERE id=1",
      "UPDATE workspace_files SET path='ends/' WHERE id=1",
      "UPDATE workspace_files SET path='a//b' WHERE id=1",
      "UPDATE workspace_files SET size_bytes=-1 WHERE id=1",
      "UPDATE workspace_files SET current_revision=0 WHERE id=1",
      "UPDATE workspace_file_revisions SET revision_number=0 WHERE id=1",
      "UPDATE workspace_file_revisions SET size_bytes=-1 WHERE id=1",
      "UPDATE agent_learning_jobs SET status='bad' WHERE id=1",
      "UPDATE tasks SET priority='bad' WHERE id=1",
      "UPDATE tasks SET status='bad' WHERE id=1",
      "UPDATE agent_schedule_jobs SET schedule_kind='bad' WHERE id=1",
      "UPDATE agent_schedule_jobs SET deliver='bad' WHERE id=1",
      "UPDATE agent_schedule_jobs SET repeat_remaining=-1 WHERE id=1",
      "UPDATE agent_schedule_occurrences SET status='bad' WHERE id=1",
      "UPDATE app_data_migrations SET status='bad' WHERE migration_key='seed'",
    ]) {
      await expectLater(
        db.customStatement(sql),
        throwsA(isA<SqliteException>()),
        reason: sql,
      );
    }
    await db.customStatement(
      "UPDATE agent_session_messages SET role='tool', "
      "tool_call_id='call', tool_name='read_file' WHERE id=1",
    );
    await db.customStatement(
      "UPDATE agent_session_messages SET role='notice', kind='notice', "
      "tool_call_id=NULL, tool_name=NULL WHERE id=1",
    );
    await db.customStatement(
      "UPDATE workspace_files SET scope='project', "
      "conversation_id=NULL, project_id=1 WHERE id=1",
    );
    await db.customStatement(
      "UPDATE workspace_files SET scope='home', project_id=NULL WHERE id=1",
    );
  });

  test('partial unique indexes allow tombstones and reject live duplicates', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    await _seed(db);
    await expectLater(
      db.customStatement(
        "INSERT INTO agent_sessions (session_uuid,kind,conversation_id) "
        "VALUES ('66666666-6666-4666-8666-666666666666','chat',1)",
      ),
      throwsA(isA<SqliteException>()),
    );
    await expectLater(
      db.customStatement(
        "INSERT INTO agent_session_messages "
        "(session_id,seq,role,kind,content_json) "
        "VALUES (1,1,'user','normal','[]')",
      ),
      throwsA(isA<SqliteException>()),
    );
    await expectLater(
      db.customStatement(
        "INSERT INTO agent_skill_files "
        "(skill_id,path,kind,content,size_bytes,content_hash) "
        "VALUES (1,'references/a.md','references','body',4,?)",
        ['e' * 64],
      ),
      throwsA(isA<SqliteException>()),
    );
    await expectLater(
      db.customStatement(
        "INSERT INTO agent_skill_versions "
        "(skill_id,version_number,snapshot_json,actor,reason) "
        "VALUES (1,1,'{}','user','user_edit')",
      ),
      throwsA(isA<SqliteException>()),
    );
    await expectLater(
      db.customStatement(
        "INSERT INTO workspace_file_revisions "
        "(file_id,revision_number,storage_path,size_bytes,actor) "
        "VALUES (1,1,'stored',1,'user')",
      ),
      throwsA(isA<SqliteException>()),
    );
    await expectLater(
      db.customStatement(
        "INSERT INTO agent_schedule_occurrences (job_id,due_at,status) "
        "VALUES (1,1,'due')",
      ),
      throwsA(isA<SqliteException>()),
    );
    await db.customStatement(
      "INSERT INTO workspace_files "
      "(file_uuid,scope,conversation_id,path,name,kind,size_bytes,storage_path,origin,is_deleted) "
      "VALUES ('77777777-7777-4777-8777-777777777777','chat',1,'a.txt','a.txt','document',1,'stored','user',1)",
    );
    await db.customStatement("UPDATE agent_skills SET is_deleted=1 WHERE id=1");
    await db.customStatement(
      "INSERT INTO agent_skills "
      "(name,description,frontmatter_json,body,provenance,content_hash,created_by,updated_by) "
      "VALUES ('skill','description','{}','body','user',?,'user','user')",
      ['c' * 64],
    );
    await expectLater(
      db.customStatement(
        "INSERT INTO agent_skills "
        "(name,description,frontmatter_json,body,provenance,content_hash,created_by,updated_by) "
        "VALUES ('skill','description','{}','body','user',?,'user','user')",
        ['d' * 64],
      ),
      throwsA(isA<SqliteException>()),
    );
    await expectLater(
      db.customStatement(
        "INSERT INTO workspace_files "
        "(file_uuid,scope,conversation_id,path,name,kind,size_bytes,storage_path,origin) "
        "VALUES ('88888888-8888-4888-8888-888888888888','chat',1,'a.txt','a.txt','document',1,'stored','user')",
      ),
      throwsA(isA<SqliteException>()),
    );
  });

  test(
    'conversation cleanup removes local rows and detaches shared rows',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await _seed(db);
      await db.deleteConversationChildrenCascade(1);
      for (final table in [
        'agent_sessions',
        'agent_session_messages',
        'agent_learning_jobs',
        'workspace_files',
        'workspace_file_revisions',
      ]) {
        expect(await _count(db, table), 0, reason: table);
      }
      final task = await db
          .customSelect('SELECT source_conversation_id FROM tasks WHERE id=1')
          .getSingle();
      expect(task.read<int?>('source_conversation_id'), isNull);
      final job = await db
          .customSelect(
            'SELECT conversation_id,paused,paused_reason '
            'FROM agent_schedule_jobs WHERE id=1',
          )
          .getSingle();
      expect(job.read<int?>('conversation_id'), isNull);
      expect(job.read<int>('paused'), 1);
      expect(job.read<String>('paused_reason'), 'conversation_deleted');
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    },
  );
}
