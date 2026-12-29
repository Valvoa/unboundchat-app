// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

Future<void> migrateToV28(Migrator m, AppDatabase db) async {
  // Migration from version 27 to 28: Add local projects and file
  // vaults attachable to conversations and agent runs.
  if (!await db.tableExists('projects')) {
    await m.createTable(db.projects);
  }
  if (!await db.columnExists('conversations', 'project_id')) {
    await m.addColumn(db.conversations, db.conversations.projectId);
  }
  if (!await db.tableExists('project_files')) {
    await m.createTable(db.projectFiles);
  }
  if (!await db.tableExists('project_file_revisions')) {
    await m.createTable(db.projectFileRevisions);
  }
  await db.createProjectIndexes();
}
