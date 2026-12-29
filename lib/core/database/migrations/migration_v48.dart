// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 47 to 48: local Hermes prompt-answer sidecars.
Future<void> migrateToV48(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('hermes_message_prompt_states')) {
    await m.createTable(db.hermesMessagePromptStates);
  }
  await db.createHermesIndexes();
}
