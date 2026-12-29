// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Adds the device-local delete tombstones for agent messages, then their two
/// partial unique indexes. Existing rows are untouched: deletes made before
/// v73 left no trace, so the new table starts empty.
Future<void> migrateToV73(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('hermes_message_tombstones')) {
    await m.createTable(db.hermesMessageTombstones);
  }
  await db.createHermesIndexes();
}
