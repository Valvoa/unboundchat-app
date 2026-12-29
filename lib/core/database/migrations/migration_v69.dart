// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

Future<void> migrateToV69(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('local_file_cleanup_intents')) {
    await m.createTable(db.localFileCleanupIntents);
  }
}
