// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Adds private, device-local traces without changing existing chat data.
Future<void> migrateToV66(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('agent_trace_records')) {
    await m.createTable(db.agentTraceRecords);
  }
  await db.createAgentTraceIndexes();
}
