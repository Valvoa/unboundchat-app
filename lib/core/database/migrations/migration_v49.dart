// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../database.dart';

/// Migration from version 48 to 49: immutable Hermes parent topology metadata.
Future<void> migrateToV49(Migrator m, AppDatabase db) async {
  if (!await db.columnExists(
    'hermes_channel_bindings',
    'remote_parent_known',
  )) {
    await m.addColumn(
      db.hermesChannelBindings,
      db.hermesChannelBindings.remoteParentKnown,
    );
  }
  if (!await db.columnExists(
    'hermes_channel_bindings',
    'remote_parent_channel_id',
  )) {
    await m.addColumn(
      db.hermesChannelBindings,
      db.hermesChannelBindings.remoteParentChannelId,
    );
  }
}
