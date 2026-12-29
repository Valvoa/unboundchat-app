// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Persist historic stock routing and distinguish detached upload authority
/// from acknowledged and intentionally unsupported workspace content.
Future<void> migrateToV59(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('runtime_v2_sync_aliases')) {
    await m.createTable(db.runtimeV2SyncAliases);
  }
  if (!await db.tableExists('runtime_v2_file_cleanup_intents')) {
    await m.createTable(db.runtimeV2FileCleanupIntents);
  }
  if (!await db.tableExists('sync_generation_reconciliations')) {
    await m.createTable(db.syncGenerationReconciliations);
  }
  if (await db.tableExists('workspace_files') &&
      !await db.columnExists('workspace_files', 'sync_disposition')) {
    await m.addColumn(db.workspaceFiles, db.workspaceFiles.syncDisposition);
  }
  if (await db.tableExists('workspace_files')) {
    // Preserve positive evidence only. Unknown unqueued native files remain
    // detached until the user explicitly grants initial upload authority.
    // Oversize bytes and unadopted legacy pointers already have a documented
    // device-only policy and must not become eligible merely through reset.
    await db.customStatement(
      "UPDATE workspace_files SET sync_disposition = CASE "
      "WHEN pending_sync = 1 THEN 'eligible' "
      "WHEN sync_id IS NOT NULL THEN 'acknowledged' "
      "WHEN size_bytes > 26214400 OR "
      "((legacy_project_file_id IS NOT NULL OR "
      "legacy_agent_workspace_file_id IS NOT NULL) AND "
      "(storage_path LIKE '/%' OR storage_path LIKE '_:%')) "
      "THEN 'localOnly' ELSE 'detached' END "
      "WHERE sync_disposition = 'detached'",
    );
  }
}
