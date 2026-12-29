// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV7(Migrator m, AppDatabase db) async {
  // Migration from version 6 to 7: Add lastReadAt column for unread tracking
  await addColumnIfMissing(
    m,
    db,
    db.conversations,
    db.conversations.lastReadAt,
  );
}
