// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Retains original receipt authority independently of mutable retry fences.
/// Existing NULL receipt debt stays unbound; no approval is inferred/minted.
Future<void> migrateToV61(Migrator m, AppDatabase db) async {
  if (await db.tableExists('hermes_message_media') &&
      !await db.columnExists(
        'hermes_message_media',
        'original_transfer_authority',
      )) {
    // Historical SQL must remain stable after the generated getter is removed.
    await db.customStatement(
      "ALTER TABLE hermes_message_media ADD COLUMN original_transfer_authority TEXT "
      "CHECK (original_transfer_authority IS NULL OR (typeof(original_transfer_authority)='text' AND length(CAST(original_transfer_authority AS BLOB)) BETWEEN 1 AND 8192))",
    );
  }
}
