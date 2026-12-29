// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

/// Migration from version 39 to 40 (P140 durable inference quarantine).
///
/// Profile/digest rows and learned recipes created by older builds were enabled
/// immediately. Disable them once so model-inferred durable content cannot be
/// reused until the user reviews and explicitly enables it.
Future<void> migrateToV40(Migrator m, AppDatabase db) async {
  var rowsQuarantined = 0;
  var tableCount = 0;
  if (await db.tableExists('agent_memories') &&
      await db.columnExists('agent_memories', 'include_in_hydration')) {
    tableCount += 1;
    rowsQuarantined += await db.customUpdate('''
      UPDATE agent_memories
      SET include_in_hydration = 0,
          updated_by = 'migration'
      WHERE memory_uuid IN ('agent.profile.global', 'agent.digest.global')
        AND is_deleted = 0
        AND include_in_hydration = 1
    ''');
  }

  if (await db.tableExists('agent_skill_recipes') &&
      await db.columnExists('agent_skill_recipes', 'learned_disabled')) {
    tableCount += 1;
    rowsQuarantined += await db.customUpdate('''
      UPDATE agent_skill_recipes
      SET learned_disabled = 1,
          local_revision = local_revision + 1,
          pending_sync = 1
      WHERE origin = 'learned'
        AND is_deleted = 0
        AND learned_disabled = 0
    ''');
  }
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 39,
      toVersion: 40,
      step: 'durable_inference_quarantine',
      rowCount: rowsQuarantined,
      tableCount: tableCount,
    ),
  );
}
