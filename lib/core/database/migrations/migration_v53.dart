// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Add the inactive private-file manifest without rewriting legacy references.
Future<void> migrateToV53(Migrator m, AppDatabase db) async {
  for (final table in <TableInfo<Table, Object?>>[
    db.privateFileObjects,
    db.privateFileReferences,
    db.privateFileOperations,
    db.privateFileLeases,
  ]) {
    if (!await db.tableExists(table.actualTableName)) {
      await m.createTable(table);
    }
  }
}
