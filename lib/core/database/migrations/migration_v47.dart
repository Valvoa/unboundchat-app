// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 46 to 47: local Hermes rich-message sidecars.
Future<void> migrateToV47(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('hermes_message_rich_states')) {
    await m.createTable(db.hermesMessageRichStates);
  }
  await db.createHermesIndexes();
}
