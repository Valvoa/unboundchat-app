// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV18(Migrator m, AppDatabase db) async {
  // Migration from version 17 to 18: Add requestMetadata column to messages
  // Stores JSON metadata about what was sent to the AI (system prompt,
  // model settings, web search settings, ZDR mode, attachments count)
  await addColumnIfMissing(m, db, db.messages, db.messages.requestMetadata);
}
