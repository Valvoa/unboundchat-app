// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 45 to 46: generation-fenced Hermes recovery proof.
Future<void> migrateToV46(Migrator m, AppDatabase db) async {
  if (!await db.columnExists('hermes_gateway_accounts', 'device_generation')) {
    await m.addColumn(
      db.hermesGatewayAccounts,
      db.hermesGatewayAccounts.deviceGeneration,
    );
  }
  if (!await db.columnExists('hermes_gateway_accounts', 'pending_ack_cursor')) {
    await m.addColumn(
      db.hermesGatewayAccounts,
      db.hermesGatewayAccounts.pendingAckCursor,
    );
  }
  if (!await db.columnExists('hermes_gateway_accounts', 'recovery_state')) {
    await m.addColumn(
      db.hermesGatewayAccounts,
      db.hermesGatewayAccounts.recoveryState,
    );
  }
  if (!await db.columnExists(
    'hermes_gateway_accounts',
    'restored_awaiting_recipient',
  )) {
    await m.addColumn(
      db.hermesGatewayAccounts,
      db.hermesGatewayAccounts.restoredAwaitingRecipient,
    );
  }
  if (!await db.tableExists('hermes_history_gaps')) {
    await m.createTable(db.hermesHistoryGaps);
  }
  await db.createHermesIndexes();
}
