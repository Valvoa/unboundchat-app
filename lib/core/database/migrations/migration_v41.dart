// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 40 to 41 (durable workspace ownership labels).
///
/// Automatic import of a legacy workspace used to infer ownership from
/// `subscription_cache`, the only account identifier the local schema has ever
/// carried. Sign-out deletes that row and leaves the workspace behind, so a
/// workspace belonging to one account could present another account as its
/// owner and be imported into it without the user deciding.
///
/// This table records ownership durably instead, as opaque per-install HMACs.
/// It is deliberately created empty: a label can only be written by an
/// authenticated session that proves ownership at the time, and inventing one
/// here from `subscription_cache` would launder exactly the untrustworthy
/// signal this replaces. Workspaces predating the table therefore stay
/// unlabelled, which callers must treat as "ownership unknown".
Future<void> migrateToV41(Migrator m, AppDatabase db) async {
  if (!await db.tableExists('workspace_owners')) {
    await m.createTable(db.workspaceOwners);
  }
}
