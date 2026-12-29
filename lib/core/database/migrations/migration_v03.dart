// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV3(Migrator m, AppDatabase db) async {
  // Migration from version 2 to 3: Add thinkingContent column
  await addColumnIfMissing(m, db, db.messages, db.messages.thinkingContent);
}
