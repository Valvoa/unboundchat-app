// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Adds local-only drafts without changing message sync ownership.
Future<void> migrateToV64(Migrator m, AppDatabase db) async {
  // Sparse historic fixtures are completed by the existing schema repair.
  if (await db.tableExists('messages') &&
      !await db.columnExists('messages', 'ui_block_state')) {
    await m.addColumn(db.messages, db.messages.uiBlockState);
  }
}
