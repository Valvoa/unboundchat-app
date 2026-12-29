// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Add local SSH configuration and per-conversation grants.
Future<void> migrateToV55(Migrator m, AppDatabase db) async {
  for (final table in <TableInfo<Table, Object?>>[
    db.sshTargets,
    db.sshChatGrants,
  ]) {
    if (!await db.tableExists(table.actualTableName)) {
      await m.createTable(table);
    }
  }
}
