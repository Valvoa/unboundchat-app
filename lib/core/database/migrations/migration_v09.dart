// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV9(Migrator m, AppDatabase db) async {
  // Migration from version 8 to 9: Add web search support
  // Add web search columns to messages
  await addColumnIfMissing(m, db, db.messages, db.messages.webSearchUsed);
  await addColumnIfMissing(m, db, db.messages, db.messages.searchCost);
  // Create citations table
  await createTableIfMissing(m, db, db.citations);
  // Create search images table
  await createTableIfMissing(m, db, db.searchImages);
}
