// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';
import 'migration_guards.dart';

Future<void> migrateToV10(Migrator m, AppDatabase db) async {
  // Migration from version 9 to 10: Add sync support
  // Add sync columns to conversations
  await addColumnIfMissing(m, db, db.conversations, db.conversations.syncId);
  await addColumnIfMissing(m, db, db.conversations, db.conversations.syncedAt);
  await addColumnIfMissing(
    m,
    db,
    db.conversations,
    db.conversations.localRevision,
  );
  await addColumnIfMissing(
    m,
    db,
    db.conversations,
    db.conversations.pendingSync,
  );
  await addColumnIfMissing(m, db, db.conversations, db.conversations.isDeleted);

  // Add sync columns to messages
  await addColumnIfMissing(m, db, db.messages, db.messages.syncId);
  await addColumnIfMissing(m, db, db.messages, db.messages.syncedAt);
  await addColumnIfMissing(m, db, db.messages, db.messages.localRevision);
  await addColumnIfMissing(m, db, db.messages, db.messages.pendingSync);
  await addColumnIfMissing(m, db, db.messages, db.messages.isDeleted);

  // Create sync tables
  await createTableIfMissing(m, db, db.syncQueue);
  await createTableIfMissing(m, db, db.syncState);
}
