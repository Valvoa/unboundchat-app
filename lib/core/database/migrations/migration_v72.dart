// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Indexes the legacy revision mapping columns for databases that already
/// passed v58. Each legacy revision lookup otherwise scans every workspace
/// revision, which makes reconciliation quadratic on large histories.
Future<void> migrateToV72(Migrator m, AppDatabase db) =>
    db.createWorkspaceRevisionLegacyIndexes();
