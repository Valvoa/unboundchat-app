// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/identity/persona_migration.dart';
import 'package:unboundchat/services/agent/runtime/migration/runtime_v2_data_migrator.dart';
import 'package:unboundchat/services/agent/runtime/skills/recipes_migration.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../../../../../tool/generate_failure_alert_registry.dart'
    as registry;
import '../../../../../helpers/test_data_builders.dart';
import '../../../../../helpers/test_database.dart';

/// In-memory workspace keyed by `<projectId or 0>:<display path>`.
class _Files implements WorkspaceFileStore, WorkspaceMigrationPublisher {
  final text = <String, String>{};
  final revisionNumbers = <String, int>{};
  final writes = <String, int>{};
  bool failTrackerWrites = false;
  String? failWritePath;
  Future<void> Function(WorkspacePath)? afterWrite;

  String _key(WorkspaceScopeBinding scope, WorkspacePath path) =>
      '${scope.projectId ?? 0}:${path.display}';

  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async {
    final key = _key(scope, path);
    if (!text.containsKey(key)) return null;
    return WorkspaceEntry(
      fileUuid: key,
      path: path,
      kind: WorkspaceEntryKind.file,
      sizeBytes: text[key]!.length,
      revision: revisionNumbers[key] ?? 1,
      updatedAt: DateTime.utc(2026),
    );
  }

  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async => Uint8List.fromList(utf8.encode(text[_key(scope, path)]!));

  @override
  Future<WorkspaceEntry> writeText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    bool createOnly = false,
    void Function()? beforePublication,
    int? originRunId,
    String? mimeType,
  }) async {
    expect(actor, WorkspaceActor.migration);
    if ((failTrackerWrites && path.name.endsWith('.csv')) ||
        path.display == failWritePath) {
      throw StateError('synthetic_workspace_write_failure');
    }
    final key = _key(scope, path);
    text[key] = content;
    revisionNumbers[key] = (revisionNumbers[key] ?? 0) + 1;
    writes[key] = (writes[key] ?? 0) + 1;
    await afterWrite?.call(path);
    return (await stat(scope, path))!;
  }

  @override
  Future<WorkspaceEntry> writeMigrationText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required Object database,
    required Future<void> Function() acknowledge,
    required WorkspaceFileExpectation expectation,
    String? mimeType,
  }) async {
    final entry = await writeText(
      scope,
      path,
      content,
      actor: WorkspaceActor.migration,
      expectation: expectation,
      expectedRevision: expectation.revision,
      mimeType: mimeType,
    );
    await acknowledge();
    return entry;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RejectingMemory extends DriftMemoryRepository {
  _RejectingMemory(super.db);

  @override
  Future<MemoryWriteOutcome> apply(
    MemoryToolRequest request, {
    required MemoryBatchApplier applier,
    required MemoryWriteActor actor,
    int? runId,
    int? conversationId,
  }) async => MemoryWriteOutcome(
    response: {'success': false},
    state: await loadState(),
    changed: false,
  );
}

const _soul = '0:/home/SOUL.md';
const _tracker = '0:/home/trackers/meals.csv';

Future<AppDataMigration?> _ledger(AppDatabase db, String key) => (db.select(
  db.appDataMigrations,
)..where((t) => t.migrationKey.equals(key))).getSingleOrNull();

Future<void> _insertMealRecord(AppDatabase db, String uuid) =>
    db.customStatement(
      'INSERT INTO agent_memories (memory_uuid,type,title,summary,'
      'details_json,scope,source_label) VALUES (?,?,?,?,?,?,?)',
      [
        uuid,
        'record',
        'Lunch',
        'Soup',
        '{"category":"meals","data":{"date":"2026-09-02","food":"Soup"}}',
        'global',
        'meals',
      ],
    );

Future<void> _insertLegacyProjectFile(
  AppDatabase db, {
  required int projectId,
  required String fileName,
}) async {
  await db.customStatement(
    'INSERT INTO project_files (project_id,file_path,file_name,kind,file_size) '
    "VALUES (?,?,?,'document',4)",
    [projectId, 'vault/$fileName', fileName],
  );
  final id = await db
      .customSelect('SELECT max(id) AS id FROM project_files')
      .getSingle();
  await db.customStatement(
    'INSERT INTO project_file_revisions (project_file_id,revision_number,'
    'file_path,file_size) VALUES (?,1,?,4)',
    [id.read<int>('id'), 'vault/$fileName'],
  );
}

void main() {
  late AppDatabase db;
  late _Files files;
  late List<String> logs;

  setUp(() {
    db = createTestDatabase();
    files = _Files();
    logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    AppLogger.instance.clearBreadcrumbSink();
    await db.close();
  });

  RuntimeV2DataMigrator migrator({
    String? legacySettingsJson,
    DriftSkillRepository? skills,
    MemoryRepository? memory,
  }) => RuntimeV2DataMigrator(
    db,
    files,
    memory ?? DriftMemoryRepository(db),
    skills: skills,
    legacySettingsJson: () async => legacySettingsJson,
  );

  // Agent-category session lines carry the event id but not every field, so
  // each test provokes exactly one failing step.
  Iterable<String> failures() => logs.where(
    (line) => line.contains(LogEvents.agentRuntimeLegacyMigrationFailed.id),
  );

  for (final deleted in [
    <int>[0, 0],
    <int>[0, 1],
    <int>[1, 1],
  ]) {
    test('partial database duplicate task targets: $deleted', () async {
      final reports = <Map<String, Object?>>[];
      AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
        if (event == LogEvents.agentRuntimeLegacyMigrationDegraded.id) {
          reports.add(data!);
        }
      });
      // A hand-edited/partial database can lack this separately created index.
      // A normal current database cannot contain these duplicates.
      await db.customStatement('DROP INDEX tasks_legacy_memory_unique');
      await db.customStatement(
        'INSERT INTO agent_memories (memory_uuid,type,title,summary,scope) '
        "VALUES ('ambiguous-task','task','private-canary','Keep source','global'),"
        "('valid-task','task','Valid task','Import this','global')",
      );
      for (var i = 0; i < deleted.length; i++) {
        await db.customStatement(
          'INSERT INTO tasks (task_uuid,title,legacy_memory_uuid,is_deleted) '
          'VALUES (?,?,?,?)',
          [
            '00000000-0000-4000-8000-00000000000$i',
            'Existing $i',
            'ambiguous-task',
            deleted[i],
          ],
        );
      }
      final before = await db.select(db.tasks).get();
      expect(await migrator().runPending(), isEmpty);
      expect(failures(), isEmpty);
      final source = await (db.select(
        db.agentMemories,
      )..where((t) => t.memoryUuid.equals('ambiguous-task'))).getSingle();
      expect(source.status.name, 'archived');
      expect(source.updatedBy, 'migration_quarantine');
      expect(source.summary, 'Keep source');
      expect(source.title, 'private-canary');
      expect(source.isDeleted, isFalse);
      final tasks = await db.select(db.tasks).get();
      expect(tasks, hasLength(3));
      expect(tasks.take(2), before);
      expect(tasks.last.legacyMemoryUuid, 'valid-task');
      final degraded = logs.where(
        (line) =>
            line.contains('event=agent.runtime_legacy_migration.degraded'),
      );
      expect(degraded, hasLength(1));
      expect(
        degraded.single,
        contains('errorCode=legacy_memory_task_ambiguous'),
      );
      expect(reports.single['count'], '1');
      expect(reports.single['errorCode'], 'legacy_memory_task_ambiguous');
      expect(reports.toString(), isNot(contains('private-canary')));
      expect(degraded.single, contains('errorType='));
      expect(logs.join(), isNot(contains('private-canary')));
      expect(
        (await _ledger(db, RuntimeV2DataMigrator.memoryKey))?.status,
        'completed',
      );
      logs.clear();
      expect(await migrator().runPending(), isEmpty);
      expect(
        await migrator().runPending(
          trigger: RuntimeV2MigrationTrigger.syncPull,
        ),
        isEmpty,
      );
      expect(degraded, isEmpty);
      expect(failures(), isEmpty);
      expect(await db.select(db.tasks).get(), tasks);
      expect(
        await (db.select(
          db.agentMemories,
        )..where((t) => t.id.equals(source.id))).getSingle(),
        source,
      );
    });
  }

  test('legacy migration events and codes reach the triage registries', () {
    final events = registry.readEvents();
    final codes = registry.readCodes();
    final relay = File(
      'relay/src/failure-alert-registry.ts',
    ).readAsStringSync();
    final snapshots =
        Directory('supabase/migrations')
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('_failure_alert_registry.sql'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    final sql = snapshots.last.readAsStringSync();
    for (final event in [
      LogEvents.agentRuntimeLegacyMigrationFailed,
      LogEvents.agentRuntimeLegacyMigrationDegraded,
    ]) {
      expect(LogEvents.values, contains(event));
      expect(events, contains(event.id));
      expect(relay, contains('"${event.id}"'));
      expect(sql, contains("('event', '${event.id}')"));
    }
    for (final code in [
      'runtime_legacy_migration_failed',
      'legacy_memory_task_ambiguous',
    ]) {
      expect(codes, contains(code));
      expect(relay, contains('"$code"'));
      expect(sql, contains("('code', '$code')"));
    }
  });

  for (final bumpRevision in [false, true]) {
    test('retirement retains an interleaved source edit: '
        'revision=$bumpRevision', () async {
      await db.customStatement(
        'INSERT INTO agent_memories (memory_uuid,type,title,summary,scope) '
        "VALUES ('edited-note','preference','Style','Original','global')",
      );
      files.afterWrite = (path) async {
        if (path.display != '/home/memory-archive.md') return;
        files.afterWrite = null;
        await db.customStatement(
          'UPDATE agent_memories SET summary = ?, local_revision = ? '
          'WHERE memory_uuid = ?',
          ['private-canary-new', bumpRevision ? 7 : 0, 'edited-note'],
        );
      };
      expect(await migrator().runPending(), isEmpty);
      final source = await (db.select(
        db.agentMemories,
      )..where((t) => t.memoryUuid.equals('edited-note'))).getSingle();
      expect(source.status.name, 'active');
      expect(source.localRevision, bumpRevision ? 7 : 0);
      expect(source.summary, 'private-canary-new');
      expect(files.text['0:/home/memory-archive.md'], contains('Original'));
      expect(logs.join(), isNot(contains('private-canary-new')));
      expect(logs.join(), contains('reason=source_changed'));
      expect(logs.join(), contains('recordCount=1'));
      expect(await migrator().runPending(), isEmpty);
      expect(
        files.text['0:/home/memory-archive.md'],
        contains('private-canary-new'),
      );
      final retired = await (db.select(
        db.agentMemories,
      )..where((t) => t.memoryUuid.equals('edited-note'))).getSingle();
      expect(retired.status.name, 'archived');
      expect(retired.localRevision, bumpRevision ? 8 : 1);
    });
  }

  test(
    'a task changed during file writes imports its current snapshot later',
    () async {
      await db.customStatement(
        'INSERT INTO agent_memories (memory_uuid,type,title,summary,scope) '
        "VALUES ('task-race','task','Old task','Original','global'),"
        "('archive-race','preference','Style','Brief','global')",
      );
      files.afterWrite = (path) async {
        if (path.display != '/home/memory-archive.md') return;
        files.afterWrite = null;
        await db.customStatement(
          "UPDATE agent_memories SET title = 'Current task', "
          "local_revision = 3 WHERE memory_uuid = 'task-race'",
        );
      };
      expect(await migrator().runPending(), isEmpty);
      expect(await db.select(db.tasks).get(), isEmpty);
      final source = await (db.select(
        db.agentMemories,
      )..where((t) => t.memoryUuid.equals('task-race'))).getSingle();
      expect(source.status.name, 'active');
      expect(await migrator().runPending(), isEmpty);
      expect((await db.select(db.tasks).getSingle()).title, 'Current task');
      expect(failures(), isEmpty);
    },
  );

  test(
    'legacy tracker schema changes migrate without changing existing CSV',
    () async {
      // The old record writer allowed different data keys in the same category.
      // A prior migration/pass/device may already have emitted the first schema.
      const prior = 'date,drink\r\n2026-09-01,"Tea, milk"\r\n';
      files.text[_tracker] = prior;
      await _insertMealRecord(db, 'schema-change');

      expect(await migrator().runPending(), isEmpty);
      expect(files.text[_tracker], prior);
      final supplemental = files.text.entries.where(
        (entry) => entry.key.startsWith('0:/home/trackers/legacy-'),
      );
      expect(supplemental, hasLength(1));
      expect(supplemental.single.value, 'date,food\r\n2026-09-02,Soup\r\n');
      final digest = sha256.convert(
        utf8.encode(jsonEncode(['meals', supplemental.single.value])),
      );
      expect(supplemental.single.key, '0:/home/trackers/legacy-$digest.csv');
      expect(
        (await db.select(db.agentMemories).getSingle()).status.name,
        'archived',
      );
      final degraded = logs.where(
        (line) =>
            line.contains('event=agent.runtime_legacy_migration.degraded'),
      );
      expect(degraded, hasLength(1));
      expect(
        degraded.single,
        contains('errorCode=legacy_memory_tracker_header_conflict'),
      );
      expect(degraded.single, contains('errorType='));
      expect(failures(), isEmpty);
      final writes = Map.of(files.writes);
      logs.clear();
      expect(await migrator().runPending(), isEmpty);
      expect(
        await migrator().runPending(
          trigger: RuntimeV2MigrationTrigger.syncPull,
        ),
        isEmpty,
      );
      expect(files.writes, writes);
      expect(degraded, isEmpty);
    },
  );

  test(
    'quoted multiline tracker columns retain complete headers and rows',
    () async {
      // Legacy record data keys are arbitrary JSON strings, including quoted
      // CRLFs. A physical line split is not a CSV header boundary.
      const header = 'date,"note""\r\nkind"\r\n';
      files.text[_tracker] = '${header}2026-09-01,Tea\r\n';
      await db.customStatement(
        'INSERT INTO agent_memories (memory_uuid,type,title,summary,'
        'details_json,scope,source_label) VALUES (?,?,?,?,?,?,?)',
        [
          'multiline-column',
          'record',
          'Lunch',
          'Soup',
          jsonEncode({
            'category': 'meals',
            'data': {'date': '2026-09-02', 'note"\r\nkind': 'Soup'},
          }),
          'global',
          'meals',
        ],
      );
      expect(await migrator().runPending(), isEmpty);
      expect(
        files.text[_tracker],
        '${header}2026-09-01,Tea\r\n2026-09-02,Soup\r\n',
      );
      final writes = Map.of(files.writes);
      expect(await migrator().runPending(), isEmpty);
      expect(files.writes, writes);
      expect(failures(), isEmpty);
    },
  );

  test(
    'supplemental tracker survives an interrupted pass without duplication',
    () async {
      final project = await insertTestProject(db);
      files.text[_tracker] = 'date,drink\r\n2026-09-01,Tea\r\n';
      await _insertMealRecord(db, 'interrupted-record');
      await db.customStatement(
        'INSERT INTO agent_memories '
        '(memory_uuid,type,title,summary,scope,project_id) VALUES (?,?,?,?,?,?)',
        [
          'project-note',
          'decision',
          'Plan',
          'private-canary',
          'project',
          project.id,
        ],
      );
      files.failWritePath = '/project/AGENTS.md';
      expect(await migrator().runPending(), {RuntimeV2DataMigrator.memoryKey});
      expect(failures().single, contains('phase=project_notes_write'));
      expect(failures().single, contains('errorType=StateError'));
      expect(logs.join(), isNot(contains('private-canary')));
      expect(
        logs.where(
          (line) =>
              line.contains('event=agent.runtime_legacy_migration.degraded'),
        ),
        isEmpty,
      );
      final trackerWrites = Map.of(files.writes);
      expect(trackerWrites, hasLength(1));
      expect(
        (await db.select(db.agentMemories).get()).every(
          (row) => row.status.name == 'active',
        ),
        isTrue,
      );

      files.failWritePath = null;
      logs.clear();
      expect(await migrator().runPending(), isEmpty);
      for (final key in trackerWrites.keys) {
        expect(files.writes[key], trackerWrites[key]);
      }
      expect(
        logs.where(
          (line) =>
              line.contains('errorCode=legacy_memory_tracker_header_conflict'),
        ),
        hasLength(1),
      );
      final writes = Map.of(files.writes);
      logs.clear();
      expect(await migrator().runPending(), isEmpty);
      expect(files.writes, writes);
      expect(failures(), isEmpty);
    },
  );

  test(
    'an edited supplemental tracker is preserved and precisely reported',
    () async {
      const incoming = 'date,food\r\n2026-09-02,Soup\r\n';
      final digest = sha256.convert(
        utf8.encode(jsonEncode(['meals', incoming])),
      );
      final fallback = '0:/home/trackers/legacy-$digest.csv';
      files.text[_tracker] = 'date,drink\r\n';
      files.text[fallback] = 'private-canary,edited\r\n';
      await _insertMealRecord(db, 'edited-fallback');
      final before = Map.of(files.text);
      expect(await migrator().runPending(), {RuntimeV2DataMigrator.memoryKey});
      expect(
        failures().single,
        contains('errorCode=legacy_memory_tracker_archive_conflict'),
      );
      expect(failures().single, contains('phase=tracker_write'));
      expect(logs.join(), isNot(contains('private-canary')));
      expect(files.text, before);
      expect(
        (await db.select(db.agentMemories).getSingle()).status.name,
        'active',
      );
      // The source is valid. An actual destination conflict is retryable after
      // repair, unlike a capacity rejection of the optional seed.
      files.text.remove(fallback);
      expect(await migrator().runPending(), isEmpty);
      expect(files.text[fallback], incoming);
      expect(await migrator().runPending(), isEmpty);
    },
  );

  test(
    'unclassified seed refusals keep sources and emit a registered code',
    () async {
      await db.customStatement(
        'INSERT INTO agent_memories (memory_uuid,type,title,summary,scope) '
        "VALUES ('old-note','preference','Style','private-canary','global')",
      );
      expect(await migrator(memory: _RejectingMemory(db)).runPending(), {
        RuntimeV2DataMigrator.memoryKey,
      });
      expect(
        failures().single,
        contains('errorCode=legacy_memory_seed_rejected'),
      );
      expect(failures().single, contains('phase=seed_write'));
      expect(logs.join(), isNot(contains('private-canary')));
      expect(
        (await db.select(db.agentMemories).getSingle()).status.name,
        'active',
      );
      final writes = Map.of(files.writes);
      expect(await migrator().runPending(), isEmpty);
      expect(files.writes, writes);
      expect(await migrator().runPending(), isEmpty);
    },
  );

  for (final oversized in [false, true]) {
    test(
      'archive completes once when seed is rejected: oversized=$oversized',
      () async {
        // Valid runtime-v2 entries can fill the 2,200-character bounded store.
        // Older/synced entries may also exceed today's per-entry limit.
        final entries = oversized ? ['x' * 2001] : ['x' * 1100, 'y' * 1080];
        for (var i = 0; i < entries.length; i++) {
          await db.customStatement(
            'INSERT INTO agent_memories (memory_uuid,type,title,summary,scope) '
            'VALUES (?,?,?,?,?)',
            ['existing-$i', 'memory', 'Existing', entries[i], 'global'],
          );
        }
        await db.customStatement(
          'INSERT INTO agent_memories (memory_uuid,type,title,summary,scope) '
          "VALUES ('old-note','preference','Style','private-canary','global')",
        );
        expect(await migrator().runPending(), isEmpty);
        expect(
          files.text['0:/home/memory-archive.md'],
          contains('private-canary'),
        );
        expect(
          (await DriftMemoryRepository(db).loadState()).memoryEntries,
          entries,
        );
        final source = await (db.select(
          db.agentMemories,
        )..where((t) => t.memoryUuid.equals('old-note'))).getSingle();
        expect(source.status.name, 'archived');
        expect(source.summary, 'private-canary');
        expect(source.isDeleted, isFalse);
        final degraded = logs.where(
          (line) =>
              line.contains('event=agent.runtime_legacy_migration.degraded'),
        );
        expect(degraded, hasLength(1));
        expect(
          degraded.single,
          contains(
            oversized
                ? 'errorCode=legacy_memory_seed_entry_oversized'
                : 'errorCode=legacy_memory_seed_capacity',
          ),
        );
        expect(degraded.single, contains('errorType='));
        expect(logs.join(), isNot(contains('private-canary')));
        final writes = Map.of(files.writes);
        logs.clear();
        expect(await migrator().runPending(), isEmpty);
        expect(
          await migrator().runPending(
            trigger: RuntimeV2MigrationTrigger.syncPull,
          ),
          isEmpty,
        );
        expect(files.writes, writes);
        expect(degraded, isEmpty);
        expect(failures(), isEmpty);
      },
    );
  }

  for (final (shape, details, label) in <(String, String?, String?)>[
    ('invalid JSON', '{private-canary', null),
    ('missing details', null, null),
    ('non-object details', '[]', null),
    ('missing data map', '{"category":"private-canary"}', null),
    ('non-map data', '{"data":[]}', null),
    ('non-string category', '{"category":7,"data":{"value":1}}', null),
    ('oversized tracker path', '{"data":{"value":1}}', 'ж' * 120),
  ]) {
    test(
      'quarantines $shape once without blocking valid legacy memories',
      () async {
        await _insertMealRecord(db, 'valid-record');
        await db.customStatement(
          'INSERT INTO agent_memories (memory_uuid,type,title,summary,'
          'details_json,scope,source_label,sync_id,local_revision) '
          'VALUES (?,?,?,?,?,?,?,?,?)',
          [
            'impossible-record',
            'record',
            'private-canary-title',
            'private-canary-summary',
            details,
            'global',
            label,
            'kept-sync-id',
            4,
          ],
        );
        await db.customStatement(
          'INSERT INTO agent_memories (memory_uuid,type,title,summary,scope) '
          "VALUES ('valid-task','task','Task','Do this','global'),"
          "('valid-note','preference','Style','Short answers','global')",
        );

        expect(await migrator().runPending(), isEmpty);
        expect(failures(), isEmpty);
        expect(files.text[_tracker], contains('Soup'));
        expect(await db.select(db.tasks).get(), hasLength(1));
        expect(
          files.text['0:/home/memory-archive.md'],
          contains('Short answers'),
        );
        expect(
          (await _ledger(db, RuntimeV2DataMigrator.memoryKey))?.status,
          'completed',
        );
        final source = await (db.select(
          db.agentMemories,
        )..where((t) => t.memoryUuid.equals('impossible-record'))).getSingle();
        expect(source.status.name, 'archived');
        expect(source.updatedBy, 'migration_quarantine');
        expect(source.isDeleted, isFalse);
        expect(source.detailsJson, details);
        expect(source.title, 'private-canary-title');
        expect(source.summary, 'private-canary-summary');
        expect(source.sourceLabel, label);
        expect(source.syncId, 'kept-sync-id');
        expect(source.localRevision, 5);
        expect(source.pendingSync, isTrue);
        final quarantine = logs.where(
          (line) =>
              line.contains('event=agent.runtime_legacy_migration.degraded'),
        );
        expect(quarantine, hasLength(1));
        expect(
          quarantine.single,
          contains('errorCode=legacy_memory_record_invalid'),
        );
        expect(quarantine.single, contains('errorType=FormatException'));
        expect(logs.join(), isNot(contains('private-canary')));

        final writes = Map.of(files.writes);
        logs.clear();
        // A fresh instance represents the next launch; post-sync reconciliation
        // must also leave the terminal source row alone.
        expect(await migrator().runPending(), isEmpty);
        expect(
          await migrator().runPending(
            trigger: RuntimeV2MigrationTrigger.syncPull,
          ),
          isEmpty,
        );
        expect(quarantine, isEmpty);
        expect(failures(), isEmpty);
        expect(files.writes, writes);
        expect(
          (await (db.select(
            db.agentMemories,
          )..where((t) => t.id.equals(source.id))).getSingle()).localRevision,
          5,
        );
      },
    );
  }

  test(
    'quarantine survives another row failing after a completed ledger',
    () async {
      expect(await migrator().runPending(), isEmpty);
      await _insertMealRecord(db, 'late-valid');
      await db.customStatement(
        'INSERT INTO agent_memories (memory_uuid,type,title,summary,'
        'details_json,scope) VALUES (?,?,?,?,?,?)',
        ['late-invalid', 'record', 'private-canary', 'Keep me', '{}', 'global'],
      );
      files.failTrackerWrites = true;

      expect(
        await migrator().runPending(
          trigger: RuntimeV2MigrationTrigger.syncPull,
        ),
        {RuntimeV2DataMigrator.memoryKey},
      );
      expect(
        logs.where(
          (line) =>
              line.contains('event=agent.runtime_legacy_migration.degraded'),
        ),
        hasLength(1),
      );
      expect(failures(), hasLength(1));
      logs.clear();

      expect(await migrator().runPending(), {RuntimeV2DataMigrator.memoryKey});
      expect(
        logs.where(
          (line) =>
              line.contains('event=agent.runtime_legacy_migration.degraded'),
        ),
        isEmpty,
      );
      expect(failures(), hasLength(1));
      files.failTrackerWrites = false;
      expect(await migrator().runPending(), isEmpty);
      expect(files.text[_tracker], contains('Soup'));
      expect(
        (await db.select(db.agentMemories).get()).every(
          (row) => row.status.name == 'archived',
        ),
        isTrue,
      );
    },
  );

  test(
    'a project file added after v58 is mapped and /project switches',
    () async {
      final project = await insertTestProject(db);
      // v58 already ran on this database; the legacy Projects screen then added
      // a file without a workspace pointer.
      await _insertLegacyProjectFile(
        db,
        projectId: project.id,
        fileName: 'a.txt',
      );

      final failed = await migrator().runPending();

      expect(failed, isEmpty);
      final ledger = await _ledger(db, RuntimeV2DataMigrator.projectFilesKey);
      expect(ledger?.status, 'completed');
      final mapped = await db.select(db.workspaceFiles).getSingle();
      expect(mapped.scope, 'project');
      expect(mapped.projectId, project.id);
      expect(mapped.path, 'a.txt');
      expect(mapped.legacyProjectFileId, isNotNull);
      expect(await db.select(db.workspaceFileRevisions).get(), hasLength(1));
    },
  );

  test(
    'project files added after the switch are mapped on the next pass',
    () async {
      final project = await insertTestProject(db);
      final migration = migrator();
      await migration.runPending();
      expect(
        (await _ledger(db, RuntimeV2DataMigrator.projectFilesKey))?.status,
        'completed',
      );
      await _insertLegacyProjectFile(
        db,
        projectId: project.id,
        fileName: 'b.txt',
      );

      await migration.runPending(trigger: RuntimeV2MigrationTrigger.syncPull);

      expect((await db.select(db.workspaceFiles).getSingle()).path, 'b.txt');
    },
  );

  test('a failing step is logged and marked failed, later steps still run, '
      'and it is retried on the next pass', () async {
    // Storage failures remain retryable; valid schema drift does not fail.
    files.failTrackerWrites = true;
    await _insertMealRecord(db, 'record-1');
    final migration = migrator(
      legacySettingsJson: jsonEncode({'persona': 'My voice'}),
    );

    final failed = await migration.runPending();

    expect(failed, {RuntimeV2DataMigrator.memoryKey});
    final memoryLedger = await _ledger(db, RuntimeV2DataMigrator.memoryKey);
    expect(memoryLedger?.status, 'failed');
    expect(memoryLedger?.attempts, 1);
    expect(failures(), hasLength(1));
    expect(
      failures().single,
      contains('errorCode=runtime_legacy_migration_failed'),
    );
    expect(failures().single, contains('errorType=StateError'));
    expect(failures().single, contains('phase=tracker_write'));
    // The steps after the failed one still ran.
    expect(
      (await _ledger(db, PersonaToIdentityMigration.migrationKey))?.status,
      'completed',
    );
    expect(files.text[_soul], 'My voice');

    expect(await migration.runPending(), {RuntimeV2DataMigrator.memoryKey});
    expect((await _ledger(db, RuntimeV2DataMigrator.memoryKey))?.attempts, 2);

    files.failTrackerWrites = false;
    expect(await migration.runPending(), isEmpty);
    expect(
      (await _ledger(db, RuntimeV2DataMigrator.memoryKey))?.status,
      'completed',
    );
    expect(files.text[_tracker], contains('Soup'));
  });

  test(
    'a project step that cannot finish blocks only the memory step',
    () async {
      final project = await insertTestProject(db);
      // A path the mapping rejects keeps the switch from completing.
      await _insertLegacyProjectFile(db, projectId: project.id, fileName: '..');
      await _insertMealRecord(db, 'record-2');

      final failed = await migrator(
        legacySettingsJson: jsonEncode({'persona': 'My voice'}),
      ).runPending();

      expect(failed, {RuntimeV2DataMigrator.projectFilesKey});
      expect(
        (await _ledger(db, RuntimeV2DataMigrator.projectFilesKey))?.status,
        'failed',
      );
      expect(failures(), hasLength(1));
      // Memory waits for the project mount instead of writing project notes
      // through the legacy store.
      expect(await _ledger(db, RuntimeV2DataMigrator.memoryKey), isNull);
      expect(
        logs.where(
          (line) =>
              line.contains(LogEvents.agentRuntimeLegacyMigrationBlocked.id),
        ),
        hasLength(1),
      );
      expect(files.text[_soul], 'My voice');
    },
  );

  test(
    'an unreadable ledger fails the pass without poisoning the queue',
    () async {
      final migration = migrator();
      await db.customStatement('DROP TABLE app_data_migrations');

      // Every pass reports the failure instead of throwing, and a queued pass
      // still runs after a failed one.
      final first = migration.runPending();
      final second = migration.runPending(
        trigger: RuntimeV2MigrationTrigger.syncPull,
      );
      expect(await first, contains('pass'));
      expect(await second, contains('pass'));
    },
  );

  test('a folder created after v58 is grouped by a post-sync pass', () async {
    final folder = await insertTestFolder(db, name: 'Work', syncId: 'f-1');
    final chat = await insertTestConversation(db, folderId: folder.id);

    await migrator().runPending(trigger: RuntimeV2MigrationTrigger.syncPull);

    final project = await (db.select(
      db.projects,
    )..where((t) => t.legacyFolderId.equals(folder.id))).getSingle();
    expect(project.name, 'Work');
    expect(project.syncId, 'f-1');
    final grouped = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(chat.id))).getSingle();
    expect(grouped.projectId, project.id);

    // A second pass neither duplicates the project nor moves grouped chats.
    await migrator().runPending(trigger: RuntimeV2MigrationTrigger.syncPull);
    expect(await db.select(db.projects).get(), hasLength(1));
  });

  test(
    'a legacy memory synced in after the one-time step is migrated',
    () async {
      final migration = migrator();
      await migration.runPending();
      expect(
        (await _ledger(db, RuntimeV2DataMigrator.memoryKey))?.status,
        'completed',
      );
      await db.customStatement(
        'INSERT INTO agent_memories (memory_uuid,type,title,summary,scope) '
        "VALUES ('late-1','preference','Style','Short answers','global')",
      );

      await migration.runPending(trigger: RuntimeV2MigrationTrigger.syncPull);

      expect(
        (await (db.select(
              db.agentMemories,
            )..where((t) => t.memoryUuid.equals('late-1'))).getSingle())
            .status
            .name,
        'archived',
      );
      expect(
        files.text['0:/home/memory-archive.md'],
        contains('Short answers'),
      );

      await db.customStatement(
        'INSERT INTO agent_memories (memory_uuid,type,title,summary,scope) '
        "VALUES ('late-2','preference','Tone','Warm','global')",
      );
      await migration.runPending(trigger: RuntimeV2MigrationTrigger.syncPull);
      final archive = files.text['0:/home/memory-archive.md']!;
      expect(archive, contains('Warm'));
      expect(
        RegExp(r'^# Memory archive$', multiLine: true).allMatches(archive),
        hasLength(1),
      );
    },
  );

  group('personas_to_identity_v1 wiring', () {
    test('old preference JSON seeds SOUL once across restarts', () async {
      // Exactly what the pre-cutover settings notifier persisted.
      final stored = jsonEncode({
        'version': 1,
        'effort': 'deep',
        'memoryHydrationEnabled': true,
        'persona': 'Answer like a patient teacher.',
        'permissions': {'web_search': 'automatic'},
      });

      expect(await migrator(legacySettingsJson: stored).runPending(), isEmpty);
      expect(files.text[_soul], 'Answer like a patient teacher.');
      expect(files.writes[_soul], 1);
      final ledger = await _ledger(db, PersonaToIdentityMigration.migrationKey);
      expect(ledger?.status, 'completed');

      // A restart builds a new migrator over the same database.
      files.text.remove(_soul);
      await migrator(legacySettingsJson: stored).runPending();
      expect(files.writes[_soul], 1);
    });

    test(
      'malformed settings JSON fails the step, logged, without a crash',
      () async {
        final failed = await migrator(
          legacySettingsJson: '{"persona": "My vo',
        ).runPending();

        expect(failed, {PersonaToIdentityMigration.migrationKey});
        final ledger = await _ledger(
          db,
          PersonaToIdentityMigration.migrationKey,
        );
        expect(ledger?.status, 'failed');
        expect(failures(), hasLength(1));
        expect(logs.join('\n'), isNot(contains('My vo')));
        expect(files.text.containsKey(_soul), isFalse);
      },
    );

    test(
      'a pulled Assistant edit seeds SOUL only while it never existed',
      () async {
        final migration = migrator();
        await migration.runPending();
        expect(files.text.containsKey(_soul), isFalse);

        // A sync pull brings an edited Assistant prompt from another device.
        await (db.update(db.systemPrompts)
              ..where((p) => p.builtInKey.equals('assistant')))
            .write(const SystemPromptsCompanion(content: Value('Edited self')));
        await migration.runPending(trigger: RuntimeV2MigrationTrigger.syncPull);
        expect(files.text[_soul], 'Edited self');
        expect(files.writes[_soul], 1);
      },
    );

    test('a deleted SOUL is not re-seeded from the Assistant prompt', () async {
      final migration = migrator();
      await migration.runPending();
      await db.customStatement(
        'INSERT INTO workspace_files (file_uuid,scope,path,name,kind,'
        "size_bytes,storage_path,origin,is_deleted) VALUES ('soul','home',"
        "'SOUL.md','SOUL.md','document',1,'blob','user',1)",
      );
      await (db.update(db.systemPrompts)
            ..where((p) => p.builtInKey.equals('assistant')))
          .write(const SystemPromptsCompanion(content: Value('Edited self')));

      await migration.runPending(trigger: RuntimeV2MigrationTrigger.syncPull);

      expect(files.text.containsKey(_soul), isFalse);
    });
  });

  group('recipes_to_skills_v1 wiring', () {
    test('custom recipes are imported once', () async {
      await db.customStatement(
        'INSERT INTO agent_skill_recipes (name,description,body_markdown,origin) '
        "VALUES ('My Recipe','User note','User body','user')",
      );
      final skills = DriftSkillRepository(db);
      final migration = migrator(skills: skills);

      expect(await migration.runPending(), isEmpty);
      await migration.runPending();
      await migrator(skills: skills).runPending();

      final imported = await skills.all(includeArchived: true);
      expect(imported, hasLength(1));
      expect(imported.single.body, 'User body');
      expect(imported.single.provenance, SkillProvenance.user);
      expect(
        (await _ledger(db, RecipesToSkillsMigration.key))?.status,
        'completed',
      );
    });

    test('an import failure is marked failed and retried', () async {
      await db.customStatement(
        'INSERT INTO agent_skill_recipes (name,body_markdown,origin) '
        "VALUES ('My Recipe','User body','user')",
      );
      final skills = DriftSkillRepository(db);
      // A skill that already owns the imported name makes the import fail.
      await skills.importPackage(
        SkillPackage.fromSkillMd(
          '---\nname: my-recipe-1\ndescription: Taken\n---\nBody',
          provenance: SkillProvenance.user,
        ),
        provenance: SkillProvenance.user,
      );

      final failed = await migrator(skills: skills).runPending();

      expect(failed, {RecipesToSkillsMigration.key});
      final ledger = await _ledger(db, RecipesToSkillsMigration.key);
      expect(ledger?.status, 'failed');
      expect(ledger?.attempts, 1);
      expect(failures(), hasLength(1));
      await migrator(skills: skills).runPending();
      expect((await _ledger(db, RecipesToSkillsMigration.key))?.attempts, 2);
    });
  });
}
