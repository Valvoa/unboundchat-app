// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Adds an explicit retired reference state without changing any column or FK.
/// The original outer migration owns rollback and temporary FK enforcement.
Future<void> migrateToV62(Migrator m, AppDatabase db) async {
  // An existing incomplete parent belongs to the outer precise verifier. It
  // necessarily fails that verifier before any version stamp; running SQLite's
  // FK proof first would replace the useful missing-column error with a shape
  // mismatch. Complete parent graphs always undergo the actual FK proof below.
  final objects = db.privateFileObjects;
  if (await db.tableExists(objects.actualTableName)) {
    for (final column in objects.$columns) {
      if (!await db.columnExists(objects.actualTableName, column.name)) {
        return;
      }
    }
  }
  final table = db.privateFileReferences;
  if (await db.tableExists(table.actualTableName)) {
    // A sparse interrupted table belongs to the existing precise schema
    // verifier; never fill unknown original values to make a copy succeed.
    for (final column in table.$columns) {
      if (!await db.columnExists(table.actualTableName, column.name)) {
        return;
      }
    }
    await m.alterTable(TableMigration(table));
  } else {
    await m.createTable(table);
  }
  // The object/operation/lease graph is unchanged. Enforcement was disabled
  // BEFORE the outer transaction, so this explicit proof is mandatory here.
  if ((await db.customSelect('PRAGMA foreign_key_check').get()).isNotEmpty) {
    throw StateError('Private reference foreign keys invalid after v62');
  }
}
