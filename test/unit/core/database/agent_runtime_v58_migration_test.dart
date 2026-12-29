// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v58.dart';

import '../../../helpers/test_database.dart';

Future<int> count(AppDatabase db, String table) async =>
    (await db.customSelect('SELECT count(*) AS n FROM $table').getSingle())
        .read<int>('n');

void main() {
  test(
    'opening a v57 fixture reaches current schema with v58 rows intact',
    () async {
      final root = await Directory(
        'build/rtv2-r8-fixtures',
      ).create(recursive: true);
      final fixture = await root.createTemp('v57-');
      addTearDown(() => fixture.delete(recursive: true));
      final file = File('${fixture.path}/app.sqlite');
      final old = AppDatabase.forTesting(NativeDatabase(file));
      await old.customStatement(
        "INSERT INTO folders (name,sync_id) VALUES ('Saved','folder-sync')",
      );
      await old.customStatement(
        "INSERT INTO conversations (title,folder_id) VALUES ('chat',1)",
      );
      await old.close();
      final raw = sqlite.sqlite3.open(file.path);
      raw.execute('PRAGMA user_version=57');
      raw.close();
      final db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(db.close);
      expect(await count(db, 'projects'), 1);
      expect(
        (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
          'user_version',
        ),
        AppDatabase.currentSchemaVersion,
      );
      expect(
        (await db.customSelect('SELECT sync_id FROM projects').getSingle())
            .read<String>('sync_id'),
        'folder-sync',
      );
      expect(await count(db, 'folders'), 1);
      expect(await count(db, 'conversations'), 1);
    },
  );

  test(
    'folders become projects; grouped chats and sync identity survive',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.customStatement(
        "INSERT INTO folders (name,icon,sync_id) VALUES ('Work','📁','folder-sync')",
      );
      await db.customStatement(
        "INSERT INTO conversations (title,folder_id) VALUES ('chat',1)",
      );
      await migrateToV58(db.createMigrator(), db);
      await migrateToV58(db.createMigrator(), db);
      expect(await count(db, 'folders'), 1);
      expect(await count(db, 'projects'), 1);
      final project = await db
          .customSelect('SELECT * FROM projects')
          .getSingle();
      expect(project.read<int>('legacy_folder_id'), 1);
      expect(project.read<String>('sync_id'), 'folder-sync');
      expect(project.read<String>('icon'), '📁');
      final chat = await db
          .customSelect('SELECT * FROM conversations')
          .getSingle();
      expect(chat.read<int>('project_id'), project.read<int>('id'));
      expect(chat.read<int>('folder_id'), 1);
    },
  );

  test('project files and revisions keep pointers and sync identities', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement("INSERT INTO projects (name) VALUES ('p')");
    await db.customStatement(
      "INSERT INTO project_files (project_id,file_path,file_name,kind,file_size,sync_id) VALUES (1,'blob/p','a.txt','document',4,'project-file-sync')",
    );
    await db.customStatement(
      "INSERT INTO project_file_revisions (project_file_id,revision_number,file_path,file_size) VALUES (1,1,'blob/p-v1',4)",
    );
    await migrateToV58(db.createMigrator(), db);
    await migrateToV58(db.createMigrator(), db);
    expect(await count(db, 'project_files'), 1);
    expect(await count(db, 'workspace_files'), 1);
    expect(await count(db, 'project_file_revisions'), 1);
    expect(await count(db, 'workspace_file_revisions'), 1);
    final file = await db
        .customSelect('SELECT * FROM workspace_files')
        .getSingle();
    expect(file.read<String>('scope'), 'project');
    expect(file.read<String>('path'), 'a.txt');
    expect(file.read<String>('storage_path'), 'blob/p');
    expect(file.read<String>('sync_id'), 'project-file-sync');
    expect(file.read<int>('legacy_project_file_id'), 1);
  });

  test('run files mount in chat and revisions keep their old rows', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement(
      "INSERT INTO conversations (title) VALUES ('chat')",
    );
    await db.customStatement(
      "INSERT INTO agent_runs (conversation_id,title,query,status,sync_id) VALUES (1,'r','q','completed','12345678-aaaa')",
    );
    await db.customStatement(
      "INSERT INTO agent_workspace_files (run_id,file_path,file_name,kind,file_size,metadata,sync_id) VALUES (1,'blob/a','a.txt','document',2,'{\"source\":\"initial\"}','run-file-sync')",
    );
    await db.customStatement(
      "INSERT INTO agent_artifact_revisions (workspace_file_id,run_id,revision_number,file_path,file_size) VALUES (1,1,1,'blob/a-v1',2)",
    );
    await migrateToV58(db.createMigrator(), db);
    await migrateToV58(db.createMigrator(), db);
    expect(await count(db, 'agent_workspace_files'), 1);
    expect(await count(db, 'workspace_files'), 1);
    expect(await count(db, 'agent_artifact_revisions'), 1);
    expect(await count(db, 'workspace_file_revisions'), 1);
    final file = await db
        .customSelect('SELECT * FROM workspace_files')
        .getSingle();
    expect(file.read<String>('scope'), 'chat');
    expect(file.read<String>('path'), 'attachments/a.txt');
    expect(file.read<String>('sync_id'), 'run-file-sync');
    expect(file.read<int>('conversation_id'), 1);
  });

  test('same named input copies from different runs keep both rows', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement(
      "INSERT INTO conversations (title) VALUES ('chat')",
    );
    await db.customStatement(
      "INSERT INTO agent_runs (conversation_id,title,query,status,sync_id) VALUES (1,'r1','q','completed','aaaaaaaa-aaaa')",
    );
    await db.customStatement(
      "INSERT INTO agent_runs (conversation_id,title,query,status,sync_id) VALUES (1,'r2','q','completed','bbbbbbbb-bbbb')",
    );
    await db.customStatement(
      "INSERT INTO agent_workspace_files (run_id,file_path,file_name,kind,file_size,metadata) VALUES (1,'blob/1','a.txt','document',1,'{\"source\":\"initial\"}')",
    );
    await db.customStatement(
      "INSERT INTO agent_workspace_files (run_id,file_path,file_name,kind,file_size,metadata) VALUES (2,'blob/2','a.txt','document',1,'{\"source\":\"initial\"}')",
    );
    await migrateToV58(db.createMigrator(), db);
    expect(await count(db, 'workspace_files'), 2);
    expect(await count(db, 'agent_workspace_files'), 2);
    expect(await count(db, 'workspace_file_revisions'), 2);
  });

  test('run without a chat keeps its old workspace only', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement(
      "INSERT INTO agent_runs (title,query,status) VALUES ('r','q','completed')",
    );
    await db.customStatement(
      "INSERT INTO agent_workspace_files (run_id,file_path,file_name,kind,file_size) VALUES (1,'blob/orphan','draft.txt','document',3)",
    );
    await migrateToV58(db.createMigrator(), db);
    expect(await count(db, 'agent_workspace_files'), 1);
    expect(await count(db, 'workspace_files'), 0);
  });
}
