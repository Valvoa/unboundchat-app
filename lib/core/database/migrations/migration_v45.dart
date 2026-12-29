// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 44 to 45: fenced Hermes outbox recovery state.
Future<void> migrateToV45(
  Migrator m,
  AppDatabase db, {
  DateTime Function()? now,
}) async {
  if (!await db.columnExists('hermes_gateway_accounts', 'availability')) {
    await m.addColumn(
      db.hermesGatewayAccounts,
      db.hermesGatewayAccounts.availability,
    );
  }
  if (!await db.columnExists('hermes_channel_bindings', 'availability')) {
    await m.addColumn(
      db.hermesChannelBindings,
      db.hermesChannelBindings.availability,
    );
  }
  if (!await db.columnExists('hermes_outbox_items', 'state')) {
    await m.addColumn(db.hermesOutboxItems, db.hermesOutboxItems.state);
  }
  if (!await db.columnExists('hermes_outbox_items', 'attempt_fence')) {
    await m.addColumn(db.hermesOutboxItems, db.hermesOutboxItems.attemptFence);
  }
  if (!await db.columnExists('hermes_outbox_items', 'first_attempt_at')) {
    await m.addColumn(
      db.hermesOutboxItems,
      db.hermesOutboxItems.firstAttemptAt,
    );
  }
  if (!await db.columnExists('hermes_outbox_items', 'reason_code')) {
    await m.addColumn(db.hermesOutboxItems, db.hermesOutboxItems.reasonCode);
  }

  final migrationNow = (now ?? DateTime.now)().toUtc();
  final nowSeconds = migrationNow.millisecondsSinceEpoch ~/ 1000;
  final reviewBoundarySeconds =
      migrationNow.subtract(const Duration(days: 28)).millisecondsSinceEpoch ~/
      1000;
  await db.customStatement(
    '''
    UPDATE hermes_outbox_items
    SET first_attempt_at = created_at,
        attempt_fence = 1,
        state = CASE
          WHEN created_at <= ?
            OR created_at > ?
            OR last_attempt_at > ?
          THEN 'needsReview'
          ELSE 'backoff'
        END,
        reason_code = 'legacyAttemptUnknown'
    ''',
    [reviewBoundarySeconds, nowSeconds, nowSeconds],
  );
  await db.customStatement('DROP INDEX IF EXISTS idx_hermes_outbox_delivery');
  await db.createHermesIndexes();
}
