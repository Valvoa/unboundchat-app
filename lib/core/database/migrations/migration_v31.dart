// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';

Future<void> migrateToV31(Migrator m, AppDatabase db) async {
  final changesBefore = await _readTotalChanges(db);
  // Migration from version 30 to 31: Add local generated artifact
  // revision pointers. Existing artifact rows get a single revision
  // pointing at their current bytes; overwritten historical bytes cannot
  // be recovered.
  if (!await db.tableExists('agent_artifact_revisions')) {
    await m.createTable(db.agentArtifactRevisions);
  }
  await db.ensureAgentArtifactRevisionColumns();
  await db.backfillAgentArtifactRevisions();
  await db.createAgentArtifactRevisionIndexes();
  final changesAfter = await _readTotalChanges(db);
  AppLogger.instance.event(
    LogEvents.storageSchemaMigrationProgress,
    fields: migrationProgressFields(
      fromVersion: 30,
      toVersion: 31,
      step: 'artifact_revision_backfill',
      rowCount: changesAfter - changesBefore,
    ),
  );
}

Future<int> _readTotalChanges(AppDatabase db) async {
  final row = await db
      .customSelect('SELECT total_changes() AS row_count')
      .getSingle();
  return row.read<int>('row_count');
}
