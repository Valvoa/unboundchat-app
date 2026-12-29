// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/migration/runtime_v2_data_migrator.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late DriftWorkspaceFileStore files;
  late Directory root;
  late List<String> logs;
  const scope = WorkspaceScopeBinding();
  final path = WorkspacePath.parse('/home/trackers/meals.csv');
  const prior = 'date,food\r\n2026-09-01,Tea\r\n';
  const data =
      '{"data":{"date":"2026-09-02","food":"Rice, \\"quoted\\"\\nmeal"}}';

  setUp(() async {
    db = createTestDatabase();
    final base = Directory('build/agent10-r2')..createSync(recursive: true);
    root = await base.createTemp('tracker-');
    final storage = WorkspaceStoragePaths(root.absolute);
    files = DriftWorkspaceFileStore(
      db,
      storage,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => storage),
      ),
    );
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    await files.writeText(scope, path, prior, actor: WorkspaceActor.user);
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    await db.close();
    await root.delete(recursive: true);
  });

  Future<void> insert(String uuid) => db.customStatement(
    'INSERT INTO agent_memories (memory_uuid,type,title,summary,details_json,scope,source_label) '
    "VALUES (?,'record','Lunch','Rice',?,'global','meals')",
    [uuid, data],
  );
  RuntimeV2DataMigrator migrator() =>
      RuntimeV2DataMigrator(db, files, DriftMemoryRepository(db));
  Future<String> csv() async => utf8.decode(await files.readBytes(scope, path));

  test(
    'acknowledged tracker snapshots survive failed retirement and cohort changes',
    () async {
      await insert('first');
      await db.customStatement(
        "CREATE TRIGGER reject_retirement BEFORE UPDATE ON agent_memories WHEN NEW.status = 'archived' BEGIN SELECT RAISE(ABORT, 'synthetic_retirement_failure'); END",
      );
      expect(
        await migrator().runPending(),
        contains(RuntimeV2DataMigrator.memoryKey),
      );
      final published = await csv();
      expect(published, startsWith(prior));
      expect(published, contains('"Rice, ""quoted""\nmeal"'));
      expect(
        logs.any(
          (line) =>
              line.contains(LogEvents.agentRuntimeLegacyMigrationFailed.id) &&
              line.contains('phase=source_retirement'),
        ),
        true,
      );
      await insert(
        'second',
      ); // Equal values are a distinct source, not a retry.
      await db.customStatement('DROP TRIGGER reject_retirement');
      expect(await migrator().runPending(), isEmpty);
      final body = published.substring(prior.length);
      expect(await csv(), '$published$body');
      expect(
        (await db.select(db.agentMemories).get()).every(
          (r) => r.status.name == 'archived',
        ),
        true,
      );
      await migrator().runPending();
      expect(await csv(), '$published$body');
    },
  );
  test(
    'tracker publication rolls back when snapshot acknowledgement fails',
    () async {
      await insert('first');
      final original = await files.stat(scope, path);
      await db.customStatement(
        "CREATE TRIGGER reject_ack BEFORE INSERT ON app_data_migrations WHEN NEW.migration_key LIKE 'legacy_tracker_snapshot_v1:%' BEGIN SELECT RAISE(ABORT, 'synthetic_ack_failure'); END",
      );
      expect(
        await migrator().runPending(),
        contains(RuntimeV2DataMigrator.memoryKey),
      );
      expect(await csv(), prior);
      expect((await files.stat(scope, path))!.revision, original!.revision);
      expect(await db.select(db.workspaceFileRevisions).get(), hasLength(1));
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      expect(
        (await db.select(db.agentMemories).getSingle()).status.name,
        'active',
      );
      expect(
        logs.any(
          (line) =>
              line.contains(LogEvents.agentRuntimeLegacyMigrationFailed.id) &&
              line.contains('phase=tracker_write'),
        ),
        true,
      );
      await db.customStatement('DROP TRIGGER reject_ack');
      expect(await migrator().runPending(), isEmpty);
      expect((await csv()).split('2026-09-02'), hasLength(2));
    },
  );

  test(
    'source content changed without a revision remains eligible after publication',
    () async {
      await insert('first');
      await db.customStatement(
        "CREATE TRIGGER edit_source AFTER INSERT ON app_data_migrations WHEN NEW.migration_key LIKE 'legacy_tracker_snapshot_v1:%' BEGIN UPDATE agent_memories SET details_json = '{\"data\":{\"date\":\"2026-09-03\",\"food\":\"new content\"}}'; END",
      );
      expect(await migrator().runPending(), isEmpty);
      expect(
        (await db.select(db.agentMemories).getSingle()).status.name,
        'active',
      );
      expect(logs.any((line) => line.contains('reason=source_changed')), true);
      await db.customStatement('DROP TRIGGER edit_source');
      expect(await migrator().runPending(), isEmpty);
      expect((await csv()).split('2026-09-02'), hasLength(2));
      expect(await csv(), contains('2026-09-03,new content'));
      expect(
        (await db.select(db.agentMemories).getSingle()).status.name,
        'archived',
      );
    },
  );
  test(
    'supplemental CSV retains three distinct equal-valued sources',
    () async {
      const differentHeader = 'date,drink\r\n2026-09-01,Tea\r\n';
      await files.writeText(
        scope,
        path,
        differentHeader,
        actor: WorkspaceActor.user,
      );
      for (final uuid in ['first', 'second', 'third']) {
        await insert(uuid);
        expect(await migrator().runPending(), isEmpty);
      }
      expect(await csv(), differentHeader);
      final entries = await files.list(
        scope,
        WorkspacePath.parse('/home/trackers'),
      );
      final supplemental = entries.singleWhere(
        (entry) => entry.path.name.startsWith('legacy-'),
      );
      final text = utf8.decode(await files.readBytes(scope, supplemental.path));
      expect(text.split('date,food'), hasLength(2));
      expect(text.split('2026-09-02'), hasLength(4));
      final revision = supplemental.revision;
      await migrator().runPending();
      expect((await files.stat(scope, supplemental.path))!.revision, revision);
    },
  );
}
