// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV8(Migrator m, AppDatabase db) async {
  // Migration from version 7 to 8: Add generationId and cost columns for cost tracking
  await addColumnIfMissing(m, db, db.messages, db.messages.generationId);
  await addColumnIfMissing(m, db, db.messages, db.messages.cost);
}
