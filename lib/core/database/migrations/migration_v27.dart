// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

Future<void> migrateToV27(Migrator m, AppDatabase db) async {
  // Migration from version 26 to 27: Add per-conversation agentic
  // chat settings overrides.
  if (!await db.columnExists('conversations', 'agent_settings')) {
    await m.addColumn(db.conversations, db.conversations.agentSettings);
  }
}
