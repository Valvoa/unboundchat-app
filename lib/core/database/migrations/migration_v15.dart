// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV15(Migrator m, AppDatabase db) async {
  // Migration from version 14 to 15: Add syncId column to attachments table
  // This fixes a critical bug where attachment syncIds were based on local DB IDs,
  // causing collisions between devices. Now using UUIDs for global uniqueness.
  await addColumnIfMissing(m, db, db.attachments, db.attachments.syncId);
}
