// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Adds count receipts to the existing device-local Hermes gap storage.
/// Hermes recovery tables have no cloud-sync identity or sync triggers.
Future<void> migrateToV65(Migrator m, AppDatabase db) async {
  if (await db.tableExists('hermes_history_gaps') &&
      !await db.columnExists('hermes_history_gaps', 'missed_messages_json')) {
    await m.addColumn(
      db.hermesHistoryGaps,
      db.hermesHistoryGaps.missedMessagesJson,
    );
  }
}
