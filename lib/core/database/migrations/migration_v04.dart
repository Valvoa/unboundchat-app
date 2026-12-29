// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV4(Migrator m, AppDatabase db) async {
  // Migration from version 3 to 4: Add prompt/completion token columns
  await addColumnIfMissing(m, db, db.messages, db.messages.promptTokens);
  await addColumnIfMissing(m, db, db.messages, db.messages.completionTokens);
}
