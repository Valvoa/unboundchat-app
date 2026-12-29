// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV6(Migrator m, AppDatabase db) async {
  // Migration from version 5 to 6: Add folders table and conversation reference
  await createTableIfMissing(m, db, db.folders);
  await addColumnIfMissing(m, db, db.conversations, db.conversations.folderId);
}
