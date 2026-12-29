// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV2(Migrator m, AppDatabase db) async {
  // Migration from version 1 to 2: Add emoji column
  await addColumnIfMissing(m, db, db.conversations, db.conversations.emoji);
}
