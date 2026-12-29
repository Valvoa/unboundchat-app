// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV16(Migrator m, AppDatabase db) async {
  // Migration from version 15 to 16: Add SubscriptionCache table
  // Stores cached subscription status for offline feature gating
  await createTableIfMissing(m, db, db.subscriptionCache);
}
