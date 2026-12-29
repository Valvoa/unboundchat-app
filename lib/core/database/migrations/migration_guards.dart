// SPDX-License-Identifier: MIT
/// Idempotency guards for schema migration steps.
///
/// Drift does not run `onUpgrade` inside a transaction, and `user_version` is
/// only written once the whole ladder completes. Every `ALTER TABLE ... ADD
/// COLUMN` therefore auto-commits on its own while the database still reports
/// the *old* version. If the process dies mid-ladder — an Android low-memory
/// kill, a force-stop, a disk-full, a battery cut — the next launch replays the
/// ladder from the same starting version and re-runs steps whose effects are
/// already present.
///
/// A bare `m.addColumn` is not idempotent: the replay raises
/// `SqliteException: duplicate column name`, `onUpgrade` throws, and drift
/// caches that failure in `_migrationError` and rethrows it on **every**
/// subsequent open. The database becomes permanently unopenable and the user
/// loses all local data with no in-app recovery path.
///
/// The window is not small. v17 performs full-table cross-table updates and
/// v19 rebuilds the entire FTS index, so a large database spends minutes inside
/// the ladder with no progress UI — exactly when a user force-stops the app.
///
/// Steps from v20 onward already guard themselves with `columnExists` /
/// `tableExists` (see `migration_v28.dart`). These helpers give the earlier
/// steps the same property with less repetition, and are the reason a replay is
/// safe even before the ladder is made atomic.
library;

import 'package:drift/drift.dart';

import '../database.dart';

/// Adds [column] to [table] only when the table does not already have it.
///
/// Safe to re-run: a replayed migration step becomes a no-op instead of
/// throwing `duplicate column name`.
Future<void> addColumnIfMissing(
  Migrator m,
  AppDatabase db,
  TableInfo table,
  GeneratedColumn column,
) async {
  if (await db.columnExists(table.actualTableName, column.name)) return;
  await m.addColumn(table, column);
}

/// Creates [table] only when it does not already exist.
///
/// `m.createTable` issues a bare `CREATE TABLE`, which throws on replay. This
/// is the table-level counterpart to [addColumnIfMissing].
Future<void> createTableIfMissing(
  Migrator m,
  AppDatabase db,
  TableInfo table,
) async {
  if (await db.tableExists(table.actualTableName)) return;
  await m.createTable(table);
}
