// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

Future<void> migrateToV25(Migrator m, AppDatabase db) async {
  // Migration from version 24 to 25: Add trial columns to
  // subscription_cache for freemium trial tracking
  if (await db.tableExists('subscription_cache')) {
    if (!await db.columnExists('subscription_cache', 'trial_started_at')) {
      await m.addColumn(
        db.subscriptionCache,
        db.subscriptionCache.trialStartedAt,
      );
    }
    if (!await db.columnExists('subscription_cache', 'trial_expires_at')) {
      await m.addColumn(
        db.subscriptionCache,
        db.subscriptionCache.trialExpiresAt,
      );
    }
  }
}
