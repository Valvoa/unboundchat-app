// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Records exact device-local ownership before native publication staging.
/// Existing logical files and their retained revisions remain unchanged.
Future<void> migrateToV60(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('workspace_publication_stages')) {
    await m.createTable(db.workspacePublicationStages);
  }
}
