// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

Future<void> migrateToV32(Migrator m, AppDatabase db) async {
  // Migration from version 31 to 32: Add local-only, user-visible
  // agent memories. These rows have no sync columns and are not
  // wired into SyncQueue or Supabase sync.
  if (!await db.tableExists('agent_memories')) {
    await m.createTable(db.agentMemories);
  }
  await db.createAgentMemoryIndexes();
}
