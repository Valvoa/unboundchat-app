// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Existing replies have no authenticated multipart delivery position.
Future<void> migrateToV74(Migrator m, AppDatabase db) async {
  const table = 'hermes_message_bindings';
  if (await db.tableExists(table) &&
      !await db.columnExists(table, 'desktop_notification_sequence')) {
    await m.addColumn(
      db.hermesMessageBindings,
      db.hermesMessageBindings.desktopNotificationSequence,
    );
  }
}
