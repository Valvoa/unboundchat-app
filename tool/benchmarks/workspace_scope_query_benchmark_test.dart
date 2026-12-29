// SPDX-License-Identifier: MIT
/// Actual scoped workspace SQL, native blob reads and headless frame evidence.
///
/// Prepare the tool-only extension with `prepare_native_sqlite_probe.py`, then
/// set UNBOUND_SQLITE_STMT_PROBE to its library and run this file with Flutter
/// test. This manual benchmark is not discovered by the ordinary test suite.
/// FULLSCAN_STEP measures full-table cursor advances, not indexed row visits;
/// VM_STEP measures actual SQLite work. Neither is an invented NVISIT counter.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:ffi';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as native;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/projects/presentation/providers/runtime_project_providers.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../test/helpers/native_file_delegate.dart';

final class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.absolute.path;
}

final class _Queries extends QueryInterceptor {
  _Queries(this.connection);
  final native.Database connection;
  final rows = <Map<String, Object?>>[];
  bool capture = false;
  String phase = 'setup';
  int instructionQueries = 0;
  int skillQueries = 0;

  int metric(int code, String sql, {bool reset = true}) {
    final result = connection.select(
      'SELECT unbound_stmt_metric(?, ?, ?) value',
      [code, reset ? 1 : 0, sql],
    ).single['value'];
    expect(result, isA<int>());
    expect(
      result as int,
      greaterThanOrEqualTo(0),
      reason: 'The original live prepared statement must remain observable',
    );
    return result;
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> arguments,
  ) async {
    final watch = Stopwatch()..start();
    final result = await executor.runSelect(statement, arguments);
    watch.stop();
    if (statement.contains('FROM workspace_files')) {
      if (arguments.contains('AGENTS.md')) instructionQueries++;
      if (arguments.contains('.skills')) skillQueries++;
    }
    if (capture) {
      expect(metric(0, statement), 1);
      rows.add({
        'phase': phase,
        'sql': statement,
        'arguments': arguments,
        'materializedRows': result.length,
        'fullTableCursorAdvances': metric(1, statement),
        'vmSteps': metric(4, statement),
        'actualExecutions': metric(6, statement),
        'elapsedMicros': watch.elapsedMicroseconds,
      });
    }
    return result;
  }
}

final class _Reads extends NativeFileDelegate {
  _Reads(super.native, this.count);
  final void Function(String) count;
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    final descriptor = await super.open(mode: mode);
    if (mode == FileMode.read) count(path);
    return descriptor;
  }

  @override
  Future<Uint8List> readAsBytes() {
    count(path);
    return super.readAsBytes();
  }

  @override
  Future<String> readAsString({Encoding encoding = utf8}) {
    count(path);
    return super.readAsString(encoding: encoding);
  }
}

final class _ReadProbe extends IOOverrides {
  _ReadProbe(this.root) : originalZone = Zone.current;
  final String root;
  final Zone originalZone;

  // Preserve the genuine outer filesystem metadata implementation. The SDK
  // IOOverrides base type lookup does not use the ordinary native path adapter.
  @override
  Future<FileSystemEntityType> fseGetType(String path, bool followLinks) =>
      originalZone.run(
        () => FileSystemEntity.type(path, followLinks: followLinks),
      );
  @override
  FileSystemEntityType fseGetTypeSync(String path, bool followLinks) =>
      originalZone.run(
        () => FileSystemEntity.typeSync(path, followLinks: followLinks),
      );
  final physicalReads = <String>[];
  @override
  File createFile(String path) => _Reads(super.createFile(path), (actual) {
    if (actual.startsWith('$root/')) physicalReads.add(actual);
  });
}

final class _Heartbeat extends StatefulWidget {
  const _Heartbeat(this.ticks);
  final List<int> ticks;
  @override
  State<_Heartbeat> createState() => _HeartbeatState();
}

final class _HeartbeatState extends State<_Heartbeat>
    with SingleTickerProviderStateMixin {
  late final Ticker ticker;
  int value = 0;
  @override
  void initState() {
    super.initState();
    ticker = createTicker((_) {
      widget.ticks.add(developer.Timeline.now);
      setState(() => value++);
    })..start();
  }

  @override
  void dispose() {
    ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.ltr,
    child: Text('Measured frame $value'),
  );
}

Map<String, Object> _summary(List<int> values) {
  expect(values, isNotEmpty);
  final sorted = List<int>.of(values)..sort();
  int percentile(double p) => sorted[(sorted.length * p).ceil() - 1];
  return {
    'samples': sorted.length,
    'p50Micros': percentile(.5),
    'p95Micros': percentile(.95),
    'maxMicros': sorted.last,
  };
}

Future<void> _waitUntil(bool Function() condition) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > const Duration(seconds: 10)) {
      throw StateError('The actual scoped query completion was not observed');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  final binding = LiveTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    'many-project SQL and unchanged-content provider work',
    (tester) async {
      final path = Platform.environment['UNBOUND_SQLITE_STMT_PROBE'];
      if (path == null || !File(path).existsSync()) {
        throw StateError(
          'The prepared exact native statement probe is required',
        );
      }
      native.sqlite3.ensureExtensionLoaded(
        native.SqliteExtension.inLibrary(
          DynamicLibrary.open(path),
          'sqlite3_unboundstmtprobe_init',
        ),
      );
      final measurements = <Map<String, Object?>>[];
      final scopedVmSteps = <int>[];
      for (final unrelated in [20000, 200000]) {
        final connection = native.sqlite3.openInMemory();
        final queries = _Queries(connection);
        final db = AppDatabase.forTesting(
          NativeDatabase.opened(connection).interceptWith(queries),
        );
        final root = await Directory.systemTemp.createTemp(
          'workspace-scope-native-',
        );
        final previousPaths = PathProviderPlatform.instance;
        AppDirectories.clearCache();
        PathProviderPlatform.instance = _Paths(root);
        ProviderContainer? container;
        final frames = <FrameTiming>[];
        final ticks = <int>[];
        void timing(List<FrameTiming> values) => frames.addAll(values);
        try {
          await db.customStatement(
            "INSERT INTO projects(id,name) VALUES(1,'Selected')",
          );
          final projects = unrelated ~/ 20;
          await db.customStatement(
            'WITH RECURSIVE n(x) AS (SELECT 2 UNION ALL '
            'SELECT x+1 FROM n WHERE x < ${projects + 1}) '
            "INSERT INTO projects(id,name) SELECT x,'Synthetic '||x FROM n",
          );
          await db.customStatement(
            "INSERT INTO app_data_migrations(migration_key,status) "
            "VALUES('workspace_project_files_v1','completed')",
          );
          await db.customStatement(
            'WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL '
            'SELECT x+1 FROM n WHERE x < $unrelated) '
            'INSERT INTO workspace_files(file_uuid,scope,project_id,path,name,kind,'
            'size_bytes,storage_path,origin) '
            "SELECT printf('%08x-0000-4000-8000-000000000000',x), 'project', "
            "2+(x-1)/20,'notes/'||x||'.md',x||'.md','document',0,'unopened/'||x,'user' FROM n",
          );
          await db.customStatement(
            'WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL '
            'SELECT x+1 FROM n WHERE x < 50) '
            'INSERT INTO workspace_files(file_uuid,scope,project_id,path,name,kind,'
            'size_bytes,storage_path,origin) '
            "SELECT printf('%08x-0000-4000-8000-000000000001',x), 'project',1, "
            "'notes/'||x||'.md',x||'.md','document',0,'unopened/selected/'||x,'user' FROM n",
          );
          final storage = WorkspaceStoragePaths(root);
          final repository = ProjectRepository(
            db,
            workspaceStorage: () async => storage,
          );
          final store = DriftWorkspaceFileStore(
            db,
            storage,
            legacyProjects: LegacyProjectMountBackend(repository),
          );
          const scope = WorkspaceScopeBinding(projectId: 1);
          await store.writeText(
            scope,
            WorkspacePath.parse('/project/AGENTS.md'),
            '# Measured instructions',
            actor: WorkspaceActor.user,
          );
          await store.writeText(
            scope,
            WorkspacePath.parse('/project/.skills/measured/SKILL.md'),
            '---\nname: measured\ndescription: Actual measured skill\n---\nUse the fixture.',
            actor: WorkspaceActor.user,
          );
          // Force cold instructions through actual native bytes as well as skills.
          await db.customUpdate(
            'UPDATE workspace_files SET extracted_text=NULL WHERE project_id=1',
            updates: {db.workspaceFiles},
          );
          queries.capture = true;
          queries.phase = 'original-mount-wide-query';
          final old =
              await (db.select(db.workspaceFiles)..where(
                    (t) =>
                        t.scope.equals('project') & t.isDeleted.equals(false),
                  ))
                  .get();
          expect(old.length, unrelated + 52);
          queries.phase = 'scoped-notes';
          for (var repeat = 0; repeat < 5; repeat++) {
            final result = await store.list(
              scope,
              WorkspacePath.parse('/project/notes'),
              recursive: true,
              limit: 500,
            );
            expect(result.length, 50);
          }
          final selected = queries.rows
              .where(
                (r) =>
                    r['phase'] == 'scoped-notes' &&
                    (r['sql'] as String).contains('FROM workspace_files'),
              )
              .toList();
          expect(selected.length, 5);
          expect(selected.every((r) => r['materializedRows'] == 50), isTrue);
          expect(
            selected.every((r) => r['fullTableCursorAdvances'] == 0),
            isTrue,
          );
          // Initial native measurements:1122 VM steps and <=1074us per scoped
          // listing at both sizes. Retain small VM and ~4.6x latency margins.
          expect(
            selected.every((row) => (row['vmSteps'] as int) <= 1200),
            isTrue,
          );
          final queryTiming = _summary([
            for (final row in selected) row['elapsedMicros'] as int,
          ]);
          expect(queryTiming['p95Micros'] as int, lessThanOrEqualTo(5000));
          scopedVmSteps.add(selected.last['vmSteps'] as int);
          queries.phase = 'fixture-source-verification';
          final physicalSources = await db
              .customSelect(
                "SELECT path,storage_path FROM workspace_files WHERE project_id=1 AND path IN ('AGENTS.md','.skills/measured/SKILL.md')",
              )
              .get();
          for (final source in physicalSources) {
            final locator = source.read<String>('storage_path');
            final absolute = locator.startsWith('/')
                ? locator
                : storage.absolute(locator);
            expect(
              await File(absolute).exists(),
              isTrue,
              reason: 'Real provider fixture bytes must exist before measuring',
            );
          }
          final probe = _ReadProbe(root.path);
          binding.addTimingsCallback(timing);
          await tester.pumpWidget(_Heartbeat(ticks));
          // Separate font/first-frame startup from ongoing provider work. The
          // initial measurement mixed these lifetimes (one67ms startup gap).
          await _waitUntil(() => ticks.length >= 8 && frames.isNotEmpty);
          final startupFrames = {
            'build': _summary(
              frames.map((f) => f.buildDuration.inMicroseconds).toList(),
            ),
            'raster': _summary(
              frames.map((f) => f.rasterDuration.inMicroseconds).toList(),
            ),
            'heartbeat': _summary([
              for (var i = 1; i < ticks.length; i++) ticks[i] - ticks[i - 1],
            ]),
          };
          frames.clear();
          ticks.clear();
          await IOOverrides.runWithIOOverrides(() async {
            for (final source in physicalSources) {
              final locator = source.read<String>('storage_path');
              final actual = locator.startsWith('/')
                  ? locator
                  : storage.absolute(locator);
              expect(
                await FileSystemEntity.type(actual, followLinks: false),
                FileSystemEntityType.file,
                reason: 'Physical metadata probe must retain real files',
              );
            }
            container = ProviderContainer(
              overrides: [
                databaseProvider.overrideWithValue(db),
                projectRepositoryProvider.overrideWithValue(repository),
                workspaceFileStoreProvider.overrideWith((ref) async => store),
              ],
            );
            final instruction = container!.listen(
              projectInstructionsProvider(1),
              (_, _) {},
            );
            final skills = container!.listen(
              projectSkillsProvider(1),
              (_, _) {},
            );
            queries.phase = 'cold-providers';
            final current = await container!.read(
              projectInstructionsProvider(1).future,
            );
            final currentSkills = await container!.read(
              projectSkillsProvider(1).future,
            );
            expect(current.text, '# Measured instructions');
            expect(currentSkills.single.name, 'measured');
            expect(
              probe.physicalReads.length,
              2,
              reason:
                  'The native read probe must witness both real cold sources',
            );
            final coldReads = probe.physicalReads.length;
            final writes = <Map<String, Object?>>[];
            for (final kind in [
              'foreign-project-write',
              'selected-sync-ack',
              'foreign-chat-write',
            ]) {
              final i = queries.instructionQueries;
              final s = queries.skillQueries;
              final firstQuery = queries.rows.length;
              queries.phase = kind;
              if (kind == 'foreign-chat-write') {
                await db.customStatement(
                  "INSERT INTO conversations(id,title) VALUES(1,'Unrelated chat')",
                );
                await db.customInsert(
                  'INSERT INTO workspace_files(file_uuid,scope,conversation_id,'
                  'path,name,kind,size_bytes,storage_path,origin) '
                  "VALUES('ffffffff-ffff-4fff-8fff-ffffffffffff','chat',1,'notes.md','notes.md','document',0,'unopened/chat','user')",
                  updates: {db.workspaceFiles},
                );
              } else {
                await db.customUpdate(
                  kind == 'selected-sync-ack'
                      ? 'UPDATE workspace_files SET pending_sync=0 WHERE project_id=1'
                      : 'UPDATE workspace_files SET pending_sync=1 WHERE project_id=2',
                  updates: {db.workspaceFiles},
                );
              }
              await _waitUntil(
                () =>
                    queries.instructionQueries > i && queries.skillQueries > s,
              );
              await container!.pump();
              await Future<void>.delayed(Duration.zero);
              await container!.pump();
              expect(
                probe.physicalReads.length,
                coldReads,
                reason:
                    'Unchanged scoped content must cause zero real blob rereads',
              );
              expect(queries.rows.length - firstQuery, 2);
              writes.add({
                'kind': kind,
                'scopedSQLReruns': queries.rows.length - firstQuery,
                'additionalNativeBlobReads':
                    probe.physicalReads.length - coldReads,
              });
            }
            final report = {
              'unrelatedRows': unrelated,
              'headlessStartupSeparateFromProviders': startupFrames,
              'projects': projects + 1,
              'selectedNotes': 50,
              'coldNativeReads': coldReads,
              'writes': writes,
              'queries': List<Map<String, Object?>>.of(queries.rows),
              'actualSQLiteVersion': connection
                  .select('SELECT sqlite_version() v')
                  .single['v'],
              'actualCipherVersion': connection
                  .select('PRAGMA cipher_version')
                  .single
                  .values
                  .single,
              'measurementLimits':
                  'FULLSCAN_STEP excludes indexed row visits; VM_STEP is actual work, headless frames are not device FPS',
            };
            measurements.add(report);
            instruction.close();
            skills.close();
          }, probe);
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(frames, isNotEmpty);
          expect(ticks.length, greaterThan(2));
          measurements.last['headlessFrameBuild'] = _summary(
            frames.map((f) => f.buildDuration.inMicroseconds).toList(),
          );
          measurements.last['headlessFrameRaster'] = _summary(
            frames.map((f) => f.rasterDuration.inMicroseconds).toList(),
          );
          measurements.last['headlessHeartbeatGap'] = _summary([
            for (var i = 1; i < ticks.length; i++) ticks[i] - ticks[i - 1],
          ]);
          // Initial cold build p95 was17201us, raster1663us, gap28698us.
          // These are headless regression budgets, never physical-device FPS.
          final budgets = <String, int>{
            'headlessFrameBuild': 32000,
            'headlessFrameRaster': 5000,
            'headlessHeartbeatGap': 50000,
          };
          stdout.writeln(
            jsonEncode({
              'actualHeadlessProviderPhase': unrelated,
              'startup': startupFrames,
              'providerBuild': measurements.last['headlessFrameBuild'],
              'providerRaster': measurements.last['headlessFrameRaster'],
              'providerHeartbeat': measurements.last['headlessHeartbeatGap'],
              'budgets': budgets,
            }),
          );
          for (final budget in budgets.entries) {
            final actual = measurements.last[budget.key] as Map<String, Object>;
            expect(actual['p95Micros'] as int, lessThanOrEqualTo(budget.value));
          }
          measurements.last['empiricalBudgets'] = {
            'scopedMaterializedRows': 50,
            'scopedNativeVmStepsMax': 1200,
            'scopedQueryP95MicrosMax': 5000,
            'unchangedNativeBlobReadCalls': 0,
            'tableInvalidationScopedQueriesPerWrite': 2,
            ...budgets,
          };
        } finally {
          container?.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
          binding.removeTimingsCallback(timing);
          await db.close();
          AppDirectories.clearCache();
          PathProviderPlatform.instance = previousPaths;
          await root.delete(recursive: true);
        }
      }
      expect(
        scopedVmSteps[1],
        scopedVmSteps[0],
        reason:
            'Identical selected scope must retain identical native VM work at10x unrelated rows',
      );
      // Receipt captures observed values. Set empirical budgets from this result,
      // never from invented timing targets or synthetic device FPS.
      stdout.writeln(
        jsonEncode({
          'manyProjectMeasurements': measurements,
          'sameScopedNativeVmStepsAt10x': scopedVmSteps,
          'wholeOriginalMountQueryOnly': true,
        }),
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
