// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 43 to 44: exact relay timestamps for Hermes rows.
Future<void> migrateToV44(Migrator m, AppDatabase db) async {
  if (!await db.columnExists(
    'hermes_message_bindings',
    'relay_created_at_ms',
  )) {
    await m.addColumn(
      db.hermesMessageBindings,
      db.hermesMessageBindings.relayCreatedAtMs,
    );
  }
}
