// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Rebuild the inactive manifest tables with bounded version tags and aborts.
Future<void> migrateToV56(Migrator m, AppDatabase db) async {
  // Foreign keys are disabled by the outer migration before its transaction.
  // Both tables keep every column and row; only their CHECKs change.
  // A sparse legacy file with missing columns belongs to the later schema
  // verifier, which reports the precise incomplete table and rolls back.
  for (final table in <TableInfo<Table, Object?>>[
    db.privateFileObjects,
    db.privateFileOperations,
  ]) {
    if (await db.tableExists(table.actualTableName)) {
      for (final column in table.$columns) {
        if (!await db.columnExists(table.actualTableName, column.name)) return;
      }
    }
  }
  if (await db.tableExists('private_file_objects')) {
    await m.alterTable(TableMigration(db.privateFileObjects));
  } else {
    await m.createTable(db.privateFileObjects);
  }
  if (await db.tableExists('private_file_operations')) {
    await m.alterTable(TableMigration(db.privateFileOperations));
  } else {
    await m.createTable(db.privateFileOperations);
  }
  if ((await db.customSelect('PRAGMA foreign_key_check').get()).isNotEmpty) {
    throw StateError('Private file manifest foreign keys invalid after v56');
  }
}
