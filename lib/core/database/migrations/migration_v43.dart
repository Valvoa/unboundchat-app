// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 42 to 43: local Hermes messenger persistence.
Future<void> migrateToV43(Migrator m, AppDatabase db) async {
  if (await db.tableExists('conversations') &&
      !await db.columnExists('conversations', 'kind')) {
    await db.customStatement(
      "ALTER TABLE conversations "
      "ADD COLUMN kind TEXT NOT NULL DEFAULT 'local'",
    );
  }
  if (!await db.tableExists('hermes_gateway_accounts')) {
    await m.createTable(db.hermesGatewayAccounts);
  }
  if (!await db.tableExists('hermes_channel_bindings')) {
    await m.createTable(db.hermesChannelBindings);
  }
  if (!await db.tableExists('hermes_message_bindings')) {
    await m.createTable(db.hermesMessageBindings);
  }
  if (!await db.tableExists('hermes_outbox_items')) {
    await m.createTable(db.hermesOutboxItems);
  }
  await db.createHermesIndexes();
}
