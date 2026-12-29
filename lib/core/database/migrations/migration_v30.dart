// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

Future<void> migrateToV30(Migrator m, AppDatabase db) async {
  // Migration from version 29 to 30: Add local-only connector metadata
  // tables. Connector secrets remain outside Drift and these rows are
  // intentionally not wired into SyncQueue or Supabase sync.
  if (!await db.tableExists('connector_accounts')) {
    await m.createTable(db.connectorAccounts);
  }
  if (!await db.tableExists('connector_items')) {
    await m.createTable(db.connectorItems);
  }
  if (!await db.tableExists('connector_sync_cursors')) {
    await m.createTable(db.connectorSyncCursors);
  }
  await db.createConnectorIndexes();
}
