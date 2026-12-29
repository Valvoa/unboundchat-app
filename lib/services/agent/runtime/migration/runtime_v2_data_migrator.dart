// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/migrations/migration_v58.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/data/repositories/agent_memory_store_repository.dart';
import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/domain/memory_store/legacy_archive_builder.dart';
import '../../../../features/agent/domain/memory_store/memory_store.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../identity/persona_migration.dart';
import '../skills/recipes_migration.dart';

/// Where a migration pass started; logged so a field report can tell a
/// startup attempt from a post-sync reconcile.
enum RuntimeV2MigrationTrigger { startup, syncPull }

/// Runs deterministic post-open migrations and records each completed step in
/// the database, so a restored database keeps its migration history.
///
/// No step may take chat or sync down with it. Every step is independent,
/// idempotent and guarded: a failure is logged, marked `failed` in the ledger
/// and retried on the next pass, and the remaining steps still run. None of
/// the steps is required for a correct new turn: until
/// `workspace_project_files_v1` completes `/project` keeps reading the legacy
/// project store, and the other steps only add or archive legacy content.
///
/// Passes are serialised per instance, so a post-sync reconcile queues behind
/// a startup pass that is still running instead of racing it.
class RuntimeV2DataMigrator {
  RuntimeV2DataMigrator(
    this.db,
    this.files,
    this.memory, {
    this.skills,
    this.legacySettingsJson,
  });

  final AppDatabase db;
  final WorkspaceFileStore files;
  final MemoryRepository memory;

  /// Target of `recipes_to_skills_v1`; the step is skipped when absent.
  final DriftSkillRepository? skills;

  /// Reads the raw identity-scoped `agent_chat_settings_v1` preference, which
  /// may still carry the retired global `persona` voice.
  final Future<String?> Function()? legacySettingsJson;

  static const projectFilesKey = 'workspace_project_files_v1';
  static const memoryKey = 'legacy_memory_v1';
  static const _uuid = Uuid();
  Future<Set<String>> _tail = Future.value(const <String>{});

  /// Runs one pass over every step. This never calls a model and never throws.
  ///
  /// Returns the keys of the steps that failed in this pass.
  Future<Set<String>> runPending({
    RuntimeV2MigrationTrigger trigger = RuntimeV2MigrationTrigger.startup,
  }) {
    final pass = _tail.then((_) => _runPass(trigger));
    _tail = pass;
    return pass;
  }

  Future<Set<String>> _runPass(RuntimeV2MigrationTrigger trigger) async {
    final failed = <String>{};
    try {
      await _runSteps(trigger, failed);
    } catch (error, stackTrace) {
      // Each step guards itself; this only catches the ledger reads between
      // steps. A throw here must not poison the queue for later passes.
      failed.add('pass');
      AppLogger.instance.event(
        LogEvents.agentRuntimeLegacyMigrationFailed,
        fields: {
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.runtimeLegacyMigrationFailed,
          ),
          'step': LogValue.token('pass'),
          'trigger': LogValue.name(trigger),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
    return failed;
  }

  Future<void> _runSteps(
    RuntimeV2MigrationTrigger trigger,
    Set<String> failed,
  ) async {
    // Folders first: a project a folder becomes is the scope its files and
    // project memories land in.
    await _guard(
      'legacy_folders_reconcile',
      trigger,
      failed,
      _reconcileFolders,
    );
    await _ledgerStep(
      projectFilesKey,
      trigger,
      failed,
      _switchProjectMount,
      afterCompletion: _mapProjectFiles,
    );
    if (await _isCompleted(projectFilesKey)) {
      // Rerun on every pass: the memory step only reads rows it has not yet
      // archived, so legacy memories synced in later are picked up here.
      await _ledgerStep(
        memoryKey,
        trigger,
        failed,
        () => _migrateMemory(trigger),
        afterCompletion: () => _migrateMemory(trigger),
      );
    } else {
      // Project notes would otherwise be written through the legacy project
      // backend and could diverge from the workspace copy after the switch.
      AppLogger.instance.event(
        LogEvents.agentRuntimeLegacyMigrationBlocked,
        fields: {
          'step': LogValue.token(memoryKey),
          'trigger': LogValue.name(trigger),
          'reason': LogValue.token('project_mount_pending'),
        },
      );
    }
    final persona = PersonaToIdentityMigration(db, files);
    await _externalStep(
      PersonaToIdentityMigration.migrationKey,
      trigger,
      failed,
      () async {
        final raw = await legacySettingsJson?.call();
        final completed = await persona.run(legacySettingsJson: raw);
        return {'completed': completed ? 1 : 0};
      },
      afterCompletion: () async {
        final seeded = await persona.seedSoulFromAssistantIfUnset();
        return {'soulSeeded': seeded ? 1 : 0};
      },
    );
    final skillStore = skills;
    if (skillStore != null) {
      await _externalStep(
        RecipesToSkillsMigration.key,
        trigger,
        failed,
        () async => {
          'migrated': await RecipesToSkillsMigration(db, skillStore).run(),
        },
      );
    }
  }

  Future<bool> _isCompleted(String key) async =>
      (await _ledgerRow(key))?.status == 'completed';

  Future<AppDataMigration?> _ledgerRow(String key) => (db.select(
    db.appDataMigrations,
  )..where((t) => t.migrationKey.equals(key))).getSingleOrNull();

  /// Runs a step that owns no ledger row, logging instead of throwing.
  Future<void> _guard(
    String step,
    RuntimeV2MigrationTrigger trigger,
    Set<String> failed,
    Future<Map<String, int>> Function() body, {
    bool closedLedger = false,
  }) async {
    final watch = Stopwatch()..start();
    if (step == memoryKey) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeLegacyMigrationStarted,
        fields: {
          'step': LogValue.token(step),
          'trigger': LogValue.name(trigger),
        },
      );
    }
    try {
      final counts = await body();
      final changed = counts.values.fold<int>(0, (sum, n) => sum + n);
      if (changed > 0 || closedLedger || step == memoryKey) {
        AppLogger.instance.event(
          LogEvents.agentRuntimeLegacyMigrationOk,
          fields: {
            'step': LogValue.token(step),
            'trigger': LogValue.name(trigger),
            'count': LogValue.count(changed),
            if ((counts['deferred'] ?? 0) > 0) ...{
              'reason': LogValue.token('source_changed'),
              'recordCount': LogValue.count(counts['deferred']!),
            },
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      }
    } catch (error, stackTrace) {
      failed.add(step);
      AppLogger.instance.event(
        LogEvents.agentRuntimeLegacyMigrationFailed,
        fields: {
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.runtimeLegacyMigrationFailed,
          ),
          'step': LogValue.token(step),
          if (error is _MemoryMigrationFailure)
            'phase': LogValue.token(error.phase),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'trigger': LogValue.name(trigger),
        },
        error: error is _MemoryMigrationFailure ? error.cause : error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Runs a ledger step once to completion, then [afterCompletion] (if any) on
  /// every later pass.
  Future<void> _ledgerStep(
    String key,
    RuntimeV2MigrationTrigger trigger,
    Set<String> failed,
    Future<Map<String, int>> Function() step, {
    Future<Map<String, int>> Function()? afterCompletion,
  }) async {
    AppDataMigration? prior;
    try {
      prior = await _ledgerRow(key);
    } catch (error, stackTrace) {
      failed.add(key);
      AppLogger.instance.event(
        LogEvents.agentRuntimeLegacyMigrationFailed,
        fields: {
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.runtimeLegacyMigrationFailed,
          ),
          'step': LogValue.token(key),
          'trigger': LogValue.name(trigger),
          'phase': LogValue.token('ledger_read'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }
    if (prior?.status == 'completed') {
      if (afterCompletion != null) {
        await _guard(key, trigger, failed, afterCompletion);
      }
      return;
    }
    final attempts = (prior?.attempts ?? 0) + 1;
    await _guard(key, trigger, failed, closedLedger: true, () async {
      await _writeLedger(
        key,
        AppDataMigrationsCompanion(
          status: const Value('running'),
          attempts: Value(attempts),
          startedAt: Value(DateTime.now()),
        ),
        insert: prior == null,
      );
      final Map<String, int> counts;
      try {
        counts = await step();
      } on Object {
        await _markFailed(key, trigger);
        rethrow;
      }
      await _writeLedger(
        key,
        AppDataMigrationsCompanion(
          status: const Value('completed'),
          completedAt: Value(DateTime.now()),
          detailsJson: Value(jsonEncode(counts)),
        ),
        insert: false,
      );
      return counts;
    });
  }

  /// Runs a migration class that keeps its own ledger row and marks its own
  /// failure, then [afterCompletion] (if any) on every later pass.
  Future<void> _externalStep(
    String key,
    RuntimeV2MigrationTrigger trigger,
    Set<String> failed,
    Future<Map<String, int>> Function() run, {
    Future<Map<String, int>> Function()? afterCompletion,
  }) async {
    final bool completed;
    try {
      completed = await _isCompleted(key);
    } catch (error, stackTrace) {
      failed.add(key);
      AppLogger.instance.event(
        LogEvents.agentRuntimeLegacyMigrationFailed,
        fields: {
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.runtimeLegacyMigrationFailed,
          ),
          'step': LogValue.token(key),
          'trigger': LogValue.name(trigger),
          'phase': LogValue.token('ledger_read'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }
    if (!completed) {
      await _guard(key, trigger, failed, run, closedLedger: true);
    } else if (afterCompletion != null) {
      await _guard(key, trigger, failed, afterCompletion);
    }
  }

  Future<void> _writeLedger(
    String key,
    AppDataMigrationsCompanion row, {
    required bool insert,
  }) async {
    if (insert) {
      await db
          .into(db.appDataMigrations)
          .insert(row.copyWith(migrationKey: Value(key)));
      return;
    }
    await (db.update(
      db.appDataMigrations,
    )..where((t) => t.migrationKey.equals(key))).write(row);
  }

  Future<void> _markFailed(
    String key,
    RuntimeV2MigrationTrigger trigger,
  ) async {
    try {
      await _writeLedger(
        key,
        const AppDataMigrationsCompanion(status: Value('failed')),
        insert: false,
      );
    } catch (error, stackTrace) {
      // The step's own failure is rethrown and logged by the caller; this
      // records that the ledger still says `running`. Both retry next pass.
      AppLogger.instance.event(
        LogEvents.agentRuntimeLegacyMigrationFailed,
        fields: {
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.runtimeLegacyMigrationFailed,
          ),
          'step': LogValue.token(key),
          'trigger': LogValue.name(trigger),
          'phase': LogValue.token('ledger_mark_failed'),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<Map<String, int>> _reconcileFolders() async {
    Future<int> ungrouped() async =>
        (await db
                .customSelect(
                  'SELECT count(*) AS n FROM conversations c WHERE '
                  'c.project_id IS NULL AND c.folder_id IS NOT NULL',
                )
                .getSingle())
            .read<int>('n');
    final before = await ungrouped();
    await db.transaction(() => reconcileLegacyFolderProjects(db));
    return {'grouped': before - await ungrouped()};
  }

  Future<int> _unmappedProjectFiles() async =>
      (await db
              .customSelect(
                'SELECT (SELECT count(*) FROM project_files p WHERE NOT EXISTS '
                '(SELECT 1 FROM workspace_files w WHERE w.legacy_project_file_id = p.id)) '
                '+ (SELECT count(*) FROM project_file_revisions p WHERE NOT EXISTS '
                '(SELECT 1 FROM workspace_file_revisions w WHERE '
                'w.legacy_project_file_revision_id = p.id)) AS n',
              )
              .getSingle())
          .read<int>('n');

  /// Maps project files the legacy writers added after v58 ran.
  Future<Map<String, int>> _mapProjectFiles() async {
    final before = await _unmappedProjectFiles();
    if (before == 0) return const {'mapped': 0};
    await db.transaction(() => mapLegacyProjectFiles(db));
    return {'mapped': before - await _unmappedProjectFiles()};
  }

  Future<Map<String, int>> _switchProjectMount() async {
    final mapped = (await _mapProjectFiles())['mapped']!;
    if (await _unmappedProjectFiles() != 0) {
      throw StateError('workspace_project_files_unmapped');
    }
    return {'mapped': mapped, 'unmapped': 0};
  }

  Future<Map<String, int>> _migrateMemory(
    RuntimeV2MigrationTrigger trigger,
  ) async {
    var phase = 'source_read';
    try {
      final rows =
          await (db.select(db.agentMemories)..where(
                (t) =>
                    t.isDeleted.equals(false) &
                    t.status.equalsValue(AgentMemoryStatus.archived).not() &
                    t.type.equalsValue(AgentMemoryType.memory).not() &
                    t.type.equalsValue(AgentMemoryType.user).not(),
              ))
              .get();
      if (rows.isEmpty) return const {'sourceRows': 0};
      phase = 'project_read';
      final projectRows = await db.select(db.projects).get();
      final projectNames = {
        for (final project in projectRows) project.id: project.name,
      };
      phase = 'source_validation';
      final records = <LegacyMemoryRecord>[];
      final recordByIdentity = <LegacyMemoryRecord, AgentMemory>{};
      var quarantined = 0;
      var deferred = 0;
      var trackerConflicts = 0;
      final ambiguousTaskIds = <int>{};
      String? seedSkippedCode;
      for (final row in rows) {
        if (row.type == AgentMemoryType.record) {
          try {
            _validateTrackerRecord(row);
          } on FormatException catch (error) {
            // Keep the complete source in the existing archive, rather than
            // guessing a tracker shape or losing it behind a completed ledger.
            // Commit before logging: later launches must not report it again.
            final changed = await _archiveMemoryRows([row], quarantined: true);
            if (changed > 0) {
              deferred += changed;
              continue;
            }
            quarantined++;
            AppLogger.instance.event(
              LogEvents.agentRuntimeLegacyMigrationDegraded,
              fields: {
                'step': LogValue.token(memoryKey),
                'trigger': LogValue.name(trigger),
                'count': LogValue.count(1),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.legacyMemoryRecordInvalid,
                ),
              },
              error: error,
            );
            continue;
          }
        }
        final record = LegacyMemoryRecord(
          type: switch (row.type) {
            AgentMemoryType.record => LegacyMemoryType.record,
            AgentMemoryType.task => LegacyMemoryType.task,
            AgentMemoryType.decision => LegacyMemoryType.decision,
            AgentMemoryType.preference => LegacyMemoryType.preference,
            AgentMemoryType.profile => LegacyMemoryType.profile,
            AgentMemoryType.continuationState => LegacyMemoryType.digest,
            _ => LegacyMemoryType.other,
          },
          title: row.title,
          summary: row.summary,
          details: row.detailsJson ?? '',
          scope:
              row.scope == AgentMemoryScope.project &&
                  row.projectId != null &&
                  projectNames.containsKey(row.projectId)
              ? LegacyProjectScope(
                  row.projectId!,
                  projectNames[row.projectId!]!,
                )
              : row.scope == AgentMemoryScope.conversation &&
                    row.conversationId != null
              ? LegacyConversationScope(row.conversationId!)
              : const LegacyGlobalScope(),
          createdAt: row.createdAt,
          updatedAt: row.updatedAt,
          category: row.type == AgentMemoryType.record ? row.sourceLabel : null,
        );
        records.add(record);
        recordByIdentity[record] = row;
      }
      phase = 'archive_build';
      final archive = buildLegacyArchive(records);
      phase = 'archive_write';
      if (archive.memoryArchiveMarkdown.isNotEmpty) {
        await _appendOnce(
          const WorkspaceScopeBinding(),
          WorkspacePath.parse('/home/memory-archive.md'),
          archive.memoryArchiveMarkdown,
        );
      }
      phase = 'tracker_write';
      for (final categoryName in archive.trackerCsv.keys) {
        final pending = <LegacyMemoryRecord>[];
        final acknowledgements = <String>[];
        var previouslyDiverted = false;
        for (final record in records) {
          if (record.type != LegacyMemoryType.record ||
              !buildLegacyArchive([
                record,
              ]).trackerCsv.containsKey(categoryName)) {
            continue;
          }
          final key = _trackerSnapshotKey(
            recordByIdentity[record]!,
            categoryName,
          );
          final receipt = await _ledgerRow(key);
          if (receipt?.status != 'completed') {
            pending.add(record);
            acknowledgements.add(key);
          } else if (receipt?.detailsJson == '{"trackerDiverted":true}') {
            previouslyDiverted = true;
          }
        }
        if (pending.isEmpty) {
          if (previouslyDiverted) trackerConflicts++;
          continue;
        }
        final category = Uri.encodeComponent(categoryName);
        final diverted = await _appendOnce(
          const WorkspaceScopeBinding(),
          WorkspacePath.parse('/home/trackers/$category.csv'),
          buildLegacyArchive(pending).trackerCsv[categoryName]!,
          trackerCategory: categoryName,
          acknowledge: (diverted) async {
            for (final key in acknowledgements) {
              // Another migrator may have published while native bytes staged.
              // Refuse its stale append and roll back both metadata and receipt.
              if (await _isCompleted(key)) {
                throw const WorkspaceException(
                  AppErrorCode.workspaceRevisionConflict,
                );
              }
              await db
                  .into(db.appDataMigrations)
                  .insert(
                    AppDataMigrationsCompanion.insert(
                      migrationKey: key,
                      status: 'completed',
                      completedAt: Value(DateTime.now()),
                      detailsJson: Value(
                        jsonEncode({'trackerDiverted': diverted}),
                      ),
                    ),
                  );
            }
          },
        );
        if (diverted || previouslyDiverted) trackerConflicts++;
      }
      phase = 'project_notes_write';
      for (final entry in archive.projectNotes.entries) {
        final scope = WorkspaceScopeBinding(projectId: entry.key);
        await _appendOnce(
          scope,
          WorkspacePath.parse('/project/AGENTS.md'),
          '## Notes\n\n${entry.value}',
        );
      }
      phase = 'seed_write';
      final seed = archive.seedMemoryEntry;
      if (seed != null &&
          !(await memory.loadState()).memoryEntries.contains(seed)) {
        final outcome = await memory.apply(
          MemoryToolRequest(HermesMemoryTarget.memory, [
            AddMemoryOperation(seed),
          ], isBatch: false),
          applier: MemoryBatchApplier(),
          actor: MemoryWriteActor.migration,
        );
        if (outcome.response['success'] != true) {
          // The archive is already durable. This optional pointer must not block
          // retirement of source rows when the bounded store cannot fit it.
          final entries = outcome.state.memoryEntries;
          seedSkippedCode = entries.any((entry) => entry.runes.length > 2000)
              ? AppErrorCode.legacyMemorySeedEntryOversized
              : [...entries, seed].join(entryDelimiter).runes.length >
                    memoryCharLimit
              ? AppErrorCode.legacyMemorySeedCapacity
              : null;
          if (seedSkippedCode == null) {
            // A rejection we cannot prove is capacity-related remains retryable.
            throw const _LegacyMemoryMigrationException(
              AppErrorCode.legacyMemorySeedRejected,
            );
          }
        }
      }
      // Task publication and retirement share one SQL transaction. Otherwise a
      // source edit during file I/O could leave an old task whose UUID prevents
      // importing the current source on the next reconciliation pass.
      deferred += await db.transaction(() async {
        phase = 'task_import';
        for (final task in archive.tasks) {
          final row = recordByIdentity[task]!;
          if (!await _sourceUnchanged(row)) continue;
          // The separate legacy UUID index can be absent in partial or
          // hand-edited databases. Keep ambiguous sources intact in quarantine
          // rather than picking a target or failing every subsequent launch.
          final existing =
              await (db.select(db.tasks)
                    ..where((t) => t.legacyMemoryUuid.equals(row.memoryUuid))
                    ..limit(2))
                  .get();
          if (existing.length > 1) {
            await _archiveMemoryRows([row], quarantined: true);
            ambiguousTaskIds.add(row.id);
            continue;
          }
          if (existing.isNotEmpty) continue;
          final details = _taskDetails(row.detailsJson);
          await db
              .into(db.tasks)
              .insert(
                TasksCompanion.insert(
                  taskUuid: _taskUuid(row.memoryUuid),
                  title: row.title,
                  notes: Value(
                    [
                      row.summary,
                      if (row.detailsJson != null) row.detailsJson!,
                    ].where((part) => part.isNotEmpty).join('\n\n'),
                  ),
                  dueAt: Value(details.$1),
                  remindAt: Value(details.$2),
                  status: Value(
                    row.status == AgentMemoryStatus.completed ? 'done' : 'open',
                  ),
                  completedAt: Value(
                    row.status == AgentMemoryStatus.completed
                        ? row.updatedAt
                        : null,
                  ),
                  sourceConversationId: Value(row.conversationId),
                  legacyMemoryUuid: Value(row.memoryUuid),
                  createdBy: const Value('migration'),
                  createdAt: Value(row.createdAt),
                  updatedAt: Value(row.updatedAt),
                  // A synced memory carries the same sync id on every device, so
                  // each device's copy of this task is the same runtime row. It is
                  // new to runtime sync: queued once at a fresh revision, whatever
                  // the memory's own sync state. An identical copy another device
                  // already uploaded is acknowledged, not re-created.
                  syncId: Value(row.syncId),
                  pendingSync: const Value(true),
                ),
              );
        }
        phase = 'source_retirement';
        return _archiveMemoryRows(
          recordByIdentity.values.where(
            (row) => !ambiguousTaskIds.contains(row.id),
          ),
        );
      });
      // Report terminal fallbacks only after source retirement commits. A later
      // launch sees archived sources and neither repeats the write nor the alert.
      if (ambiguousTaskIds.isNotEmpty) {
        _reportMemoryDegraded(
          trigger,
          AppErrorCode.legacyMemoryTaskAmbiguous,
          ambiguousTaskIds.length,
        );
      }
      if (trackerConflicts > 0) {
        _reportMemoryDegraded(
          trigger,
          AppErrorCode.legacyMemoryTrackerHeaderConflict,
          trackerConflicts,
        );
      }
      if (seedSkippedCode != null) {
        _reportMemoryDegraded(trigger, seedSkippedCode, 1);
      }
      return {
        'sourceRows': rows.length,
        'deferred': deferred,
        'quarantined': quarantined + ambiguousTaskIds.length,
        'trackerConflicts': trackerConflicts,
        'seedSkipped': seedSkippedCode == null ? 0 : 1,
        'tasks': archive.tasks.length,
        'trackers': archive.trackerCsv.length,
        'projects': archive.projectNotes.length,
      };
    } catch (error, stackTrace) {
      // The step guard owns reporting, retaining the original exception type.
      Error.throwWithStackTrace(
        _MemoryMigrationFailure(error, phase),
        stackTrace,
      );
    }
  }

  void _reportMemoryDegraded(
    RuntimeV2MigrationTrigger trigger,
    String code,
    int count,
  ) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeLegacyMigrationDegraded,
      fields: {
        'step': LogValue.token(memoryKey),
        'trigger': LogValue.name(trigger),
        'count': LogValue.count(count),
        'errorCode': LogValue.errorCode(code),
      },
      error: _LegacyMemoryMigrationException(code),
    );
  }

  /// Only deterministic source-shape errors are terminal. Filesystem and
  /// database errors still reach the step guard and retry without data loss.
  void _validateTrackerRecord(AgentMemory row) {
    final decoded = jsonDecode(row.detailsJson ?? '');
    if (decoded is! Map<String, dynamic> || decoded['data'] is! Map) {
      throw const FormatException('legacy_record_data_invalid');
    }
    final category = row.sourceLabel ?? decoded['category'] ?? row.title;
    if (category is! String ||
        WorkspacePath.tryParse(
              '/home/trackers/${Uri.encodeComponent(category)}.csv',
            ) ==
            null) {
      throw const FormatException('legacy_record_category_invalid');
    }
  }

  Future<bool> _sourceUnchanged(AgentMemory snapshot) async {
    final current = await (db.select(
      db.agentMemories,
    )..where((t) => t.id.equals(snapshot.id))).getSingleOrNull();
    // Sync can replace content without advancing the local revision. Compare
    // the complete captured row, under the retirement transaction's SQL lock.
    return current == snapshot;
  }

  Future<int> _archiveMemoryRows(
    Iterable<AgentMemory> rows, {
    bool quarantined = false,
  }) => db.transaction(() async {
    var deferred = 0;
    for (final row in rows) {
      if (!await _sourceUnchanged(row)) {
        deferred++;
        continue;
      }
      await (db.update(
        db.agentMemories,
      )..where((t) => t.id.equals(row.id))).write(
        AgentMemoriesCompanion(
          status: const Value(AgentMemoryStatus.archived),
          updatedBy: Value(quarantined ? 'migration_quarantine' : 'migration'),
          pendingSync: const Value(true),
          localRevision: Value(row.localRevision + 1),
        ),
      );
    }
    return deferred;
  });

  String _trackerSnapshotKey(AgentMemory row, String category) {
    // Sync acknowledgement flags are not source content. Excluding them lets a
    // retry recognize publication even if sync cleared pendingSync meanwhile.
    final digest = sha256.convert(
      utf8.encode(
        jsonEncode([
          row.memoryUuid,
          row.localRevision,
          row.type.name,
          row.status.name,
          row.title,
          row.summary,
          row.detailsJson,
          row.scope.name,
          row.projectId,
          row.conversationId,
          row.sourceLabel,
          row.createdAt.toIso8601String(),
          row.updatedAt.toIso8601String(),
          category,
        ]),
      ),
    );
    return 'legacy_tracker_snapshot_v1:$digest';
  }

  /// Record data keys are arbitrary strings: quoted CRLFs and escaped quotes
  /// belong to the header, so only an unquoted CRLF ends its CSV record.
  int _csvHeaderEnd(String text) {
    var quoted = false;
    for (var i = 0; i < text.length; i++) {
      final char = text.codeUnitAt(i);
      final next = i + 1 < text.length ? text.codeUnitAt(i + 1) : null;
      if (char == 0x22) {
        if (quoted && next == 0x22) {
          i++;
        } else {
          quoted = !quoted;
        }
      } else if (!quoted && char == 0x0d && next == 0x0a) {
        return i;
      }
    }
    return -1;
  }

  bool _repeatedTrackerBatch(String prior, String text) {
    final headerEnd = _csvHeaderEnd(text);
    if (headerEnd < 0) return false;
    final header = text.substring(0, headerEnd + 2);
    final body = text.substring(headerEnd + 2);
    if (!prior.startsWith(header) || body.isEmpty) return false;
    final rows = prior.substring(header.length);
    return rows.isNotEmpty &&
        rows.length % body.length == 0 &&
        rows == body * (rows.length ~/ body.length);
  }

  Future<bool> _appendOnce(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String text, {
    String? trackerCategory,
    Future<void> Function(bool diverted)? acknowledge,
    bool diverted = false,
  }) async {
    Future<void> publish(String content, WorkspaceEntry? priorEntry) async {
      if (acknowledge != null) {
        final publisher = files;
        if (publisher is! WorkspaceMigrationPublisher) {
          throw const WorkspaceGuardedWriteUnavailable();
        }
        await (publisher as WorkspaceMigrationPublisher).writeMigrationText(
          scope,
          path,
          content,
          database: db,
          acknowledge: () => acknowledge(diverted),
          expectation: priorEntry == null
              ? const WorkspaceFileExpectation.absent()
              : WorkspaceFileExpectation.revision(
                  priorEntry.revision,
                  fileUuid: priorEntry.fileUuid,
                ),
          mimeType: path.name.endsWith('.csv') ? 'text/csv' : 'text/markdown',
        );
      } else {
        await files.writeText(
          scope,
          path,
          content,
          actor: WorkspaceActor.migration,
          expectedRevision: priorEntry?.revision,
          mimeType: path.name.endsWith('.csv') ? 'text/csv' : 'text/markdown',
        );
      }
    }

    final existing = await files.stat(scope, path);
    if (existing == null) {
      await publish(text, null);
      return false;
    }
    final prior = utf8.decode(await files.readBytes(scope, path));
    if (acknowledge == null && prior.contains(text)) return false;
    String merged;
    if (path.name.endsWith('.csv')) {
      if (acknowledge != null &&
          trackerCategory == null &&
          !_repeatedTrackerBatch(prior, text)) {
        throw const _LegacyMemoryMigrationException(
          AppErrorCode.legacyMemoryTrackerArchiveConflict,
        );
      }
      final breakAt = _csvHeaderEnd(text);
      final priorBreakAt = _csvHeaderEnd(prior);
      if (breakAt < 0 ||
          priorBreakAt < 0 ||
          prior.substring(0, priorBreakAt) != text.substring(0, breakAt)) {
        if (trackerCategory == null) {
          throw const _LegacyMemoryMigrationException(
            AppErrorCode.legacyMemoryTrackerArchiveConflict,
          );
        }
        // Old records have no fixed category schema. Preserve the existing
        // tracker byte-for-byte rather than guessing how its columns map.
        // Content addressing also makes a retry after a partial pass a no-op.
        final digest = sha256.convert(
          utf8.encode(jsonEncode([trackerCategory, text])),
        );
        await _appendOnce(
          scope,
          WorkspacePath.parse('/home/trackers/legacy-$digest.csv'),
          text,
          acknowledge: acknowledge,
          diverted: true,
        );
        return true;
      }
      merged =
          '${prior.endsWith('\r\n') ? prior : '$prior\r\n'}${text.substring(breakAt + 2)}';
    } else if (path.mount == WorkspaceMount.project &&
        path.name == 'AGENTS.md' &&
        text.startsWith('## Notes\n\n')) {
      final body = text.substring('## Notes\n\n'.length);
      if (prior.contains(body)) return false;
      final heading = RegExp(
        r'^## Notes\s*$',
        multiLine: true,
      ).firstMatch(prior);
      if (heading == null) {
        merged = '${prior.trimRight()}\n\n$text';
      } else {
        final next = RegExp(
          r'^## ',
          multiLine: true,
        ).allMatches(prior, heading.end).firstOrNull;
        final end = next?.start ?? prior.length;
        merged =
            '${prior.substring(0, end).trimRight()}\n\n$body\n\n'
            '${prior.substring(end).trimLeft()}';
      }
    } else {
      // Legacy rows synced in after the first pass arrive as a second archive
      // with the same title and intro; keep one of each.
      const title = '# Memory archive\n';
      final firstGroup = text.indexOf('\n## ');
      final appended =
          prior.startsWith(title) && text.startsWith(title) && firstGroup >= 0
          ? text.substring(firstGroup + 1)
          : text;
      if (prior.contains(appended)) return false;
      merged = '${prior.trimRight()}\n\n$appended';
    }
    await publish(merged, existing);
    return false;
  }

  (DateTime?, DateTime?) _taskDetails(String? raw) {
    if (raw == null) return (null, null);
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      AppLogger.instance.event(
        LogEvents.agentRuntimeStorageMetadataDegraded,
        fields: {'source': LogValue.token('legacy_task')},
      );
      return (null, null);
    }
    if (decoded is! Map) return (null, null);
    final due = DateTime.tryParse((decoded['due_at'] ?? '').toString());
    final remind = DateTime.tryParse((decoded['remind_at'] ?? '').toString());
    return (due, remind);
  }

  /// The task uuid every device derives for the legacy memory [memoryUuid].
  ///
  /// It travels in the task payload, so a random one would make two devices'
  /// copies of the same memory differ and never converge.
  String _taskUuid(String memoryUuid) => _validUuid(memoryUuid)
      ? memoryUuid
      : _uuid.v5(_legacyTaskNamespace, 'legacy_memory_task:$memoryUuid');

  /// Frozen forever: changing it re-identifies every migrated task.
  static const _legacyTaskNamespace = 'ea3c8533-52b5-4826-905b-55e4ad5bb70f';

  bool _validUuid(String value) => RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  ).hasMatch(value);
}

/// Fixed codes survive release obfuscation; never carry source text or paths.
final class _LegacyMemoryMigrationException
    with LoggableError
    implements Exception {
  const _LegacyMemoryMigrationException(this.errorCode);

  @override
  final String errorCode;
}

/// Adds a fixed operation phase to backend errors without copying their text.
final class _MemoryMigrationFailure with LoggableError implements Exception {
  const _MemoryMigrationFailure(this.cause, this.phase);
  final Object cause;
  final String phase;

  @override
  String get errorCode => cause is LoggableError
      ? (cause as LoggableError).errorCode
      : AppErrorCode.runtimeLegacyMigrationFailed;
}
