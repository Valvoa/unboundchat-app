// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Removes obsolete policy authority while preserving messages and receipt debt.
Future<void> migrateToV63(Migrator m, AppDatabase db) async {
  final table = db.hermesMessageMedia;
  if (await db.tableExists(table.actualTableName)) {
    // Let the outer verifier name missing columns in an interrupted table.
    for (final column in table.$columns) {
      if (!await db.columnExists(table.actualTableName, column.name)) return;
    }
  }
  if (await db.columnExists(
    'hermes_message_media',
    'original_transfer_authority',
  )) {
    await m.alterTable(TableMigration(db.hermesMessageMedia));
    // Prove only the rebuilt table. Unrelated incomplete schemas belong to the
    // outer precise verifier, which must report them before any version stamp.
    if ((await db
            .customSelect('PRAGMA foreign_key_check(hermes_message_media)')
            .get())
        .isNotEmpty) {
      throw StateError('Hermes media foreign keys invalid after v63');
    }
  }
}
