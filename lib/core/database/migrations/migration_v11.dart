// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV11(Migrator m, AppDatabase db) async {
  // Migration from version 10 to 11: Add folder sync support
  // Add sync columns to folders
  await addColumnIfMissing(m, db, db.folders, db.folders.syncId);
  await addColumnIfMissing(m, db, db.folders, db.folders.syncedAt);
  await addColumnIfMissing(m, db, db.folders, db.folders.localRevision);
  await addColumnIfMissing(m, db, db.folders, db.folders.pendingSync);
  await addColumnIfMissing(m, db, db.folders, db.folders.isDeleted);
}
