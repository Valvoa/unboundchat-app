// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV70(Migrator m, AppDatabase db) async {
  final occurrences = db.agentScheduleOccurrences;
  if (await db.tableExists(occurrences.actualTableName)) {
    await addColumnIfMissing(m, db, occurrences, occurrences.missedFromAt);
    await addColumnIfMissing(m, db, occurrences, occurrences.missedThroughAt);
    await addColumnIfMissing(m, db, occurrences, occurrences.missedCount);
  }
  await createTableIfMissing(m, db, db.agentScheduledDeliveries);
  // Canonical custom indexes are reconverged by the enclosing migration
  // transaction after every declared table has been verified/repaired.
}
