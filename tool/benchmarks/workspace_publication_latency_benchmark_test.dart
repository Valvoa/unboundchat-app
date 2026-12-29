// SPDX-License-Identifier: MIT
/// Measures actual native 25 MiB publications beside cheap SQLite queries.
///
/// Run explicitly with `flutter test --no-pub` on each source revision, setting
/// `UNBOUND_WORKSPACE_BENCH_VARIANT` to the actual revision. No native operation
/// is delayed: timing includes the real copy, flush and descriptor close.
/// Transaction spans measure requested Drift ownership through commit/rollback;
/// they are covering intervals, not SQLite lock acquisition timestamps.
/// This headless benchmark makes no device frame or allocation claim.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../test/helpers/native_file_delegate.dart';

final class _Interval {
  _Interval(this.kind, this.startMicros);
  final String kind;
  final int startMicros;
  int? endMicros;

  bool overlaps(_Interval other) =>
      startMicros < other.endMicros! && other.startMicros < endMicros!;

  Map<String, Object> toJson() => {
    'kind': kind,
    'startMicros': startMicros,
    'endMicros': endMicros!,
    'durationMicros': endMicros! - startMicros,
  };
}

final class _Measurements extends QueryInterceptor {
  final clock = Stopwatch()..start();
  final native = <_Interval>[];
  final transactions = <_Interval>[];
  final activeTransactions = <TransactionExecutor, _Interval>{};
  final queries = <_Interval>[];
  bool measuring = false;

  Future<T> nativeOperation<T>(
    String kind,
    Future<T> Function() operation,
  ) async {
    if (!measuring) return operation();
    final interval = _Interval(kind, clock.elapsedMicroseconds);
    native.add(interval);
    try {
      return await operation();
    } finally {
      interval.endMicros = clock.elapsedMicroseconds;
    }
  }

  @override
  TransactionExecutor beginTransaction(QueryExecutor parent) {
    final executor = parent.beginTransaction();
    if (measuring) {
      final interval = _Interval(
        'driftRequestedOwnership',
        clock.elapsedMicroseconds,
      );
      transactions.add(interval);
      activeTransactions[executor] = interval;
    }
    return executor;
  }

  Future<void> settleTransaction(
    TransactionExecutor executor,
    Future<void> Function() settle,
  ) async {
    try {
      await settle();
    } finally {
      activeTransactions.remove(executor)?.endMicros =
          clock.elapsedMicroseconds;
    }
  }

  @override
  Future<void> commitTransaction(TransactionExecutor inner) =>
      settleTransaction(inner, inner.send);

  @override
  Future<void> rollbackTransaction(TransactionExecutor inner) =>
      settleTransaction(inner, inner.rollback);

  void reset() {
    expect(activeTransactions, isEmpty);
    native.clear();
    transactions.clear();
    queries.clear();
  }
}

final class _MeasuredFile extends NativeFileDelegate {
  _MeasuredFile(super.native, this.measurements);
  final _Measurements measurements;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    final handle = await super.open(mode: mode);
    return mode == FileMode.read
        ? handle
        : _MeasuredHandle(handle, measurements);
  }

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) => measurements.nativeOperation(
    'nativeWriteAsBytesIncludingFlush',
    () => super.writeAsBytes(bytes, mode: mode, flush: flush),
  );
}

final class _MeasuredHandle extends NativeRandomAccessFileDelegate {
  _MeasuredHandle(super.native, this.measurements);
  final _Measurements measurements;

  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) => measurements.nativeOperation(
    'nativeWriteFrom',
    () => super.writeFrom(buffer, start, end),
  );

  @override
  Future<RandomAccessFile> flush() =>
      measurements.nativeOperation('nativeFlush', super.flush);

  @override
  Future<void> close() =>
      measurements.nativeOperation('nativeDescriptorClose', super.close);
}

Map<String, Object> _latencies(Iterable<int> values) {
  final sorted = values.toList()..sort();
  expect(sorted, isNotEmpty);
  int percentile(double fraction) =>
      sorted[(fraction * sorted.length).ceil().clamp(1, sorted.length) - 1];
  return {
    'samples': sorted.length,
    'p50Micros': percentile(0.5),
    'p95Micros': percentile(0.95),
    'p99Micros': percentile(0.99),
    'maxMicros': sorted.last,
  };
}

void main() {
  const variant = String.fromEnvironment(
    'UNBOUND_WORKSPACE_BENCH_VARIANT',
    defaultValue: 'unspecified-source-revision',
  );
  const requireOutsideSql = bool.fromEnvironment(
    'UNBOUND_WORKSPACE_REQUIRE_NATIVE_OUTSIDE_SQL',
    defaultValue: true,
  );
  test('three actual 25 MiB writes alongside cheap database queries', () async {
    final measurements = _Measurements();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(measurements),
    );
    final root = await Directory.systemTemp.createTemp(
      'workspace-native-latency-',
    );
    final storage = WorkspaceStoragePaths(root);
    final files = DriftWorkspaceFileStore(
      db,
      storage,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => storage),
      ),
    );
    try {
      await db.batch((batch) {
        batch.insertAll(db.tasks, [
          for (var index = 0; index < 16; index++)
            TasksCompanion.insert(
              taskUuid:
                  'e1000000-0000-4000-8000-${index.toString().padLeft(12, '0')}',
              title: 'synthetic latency task $index',
            ),
        ]);
      });
      Future<void> query() async {
        final interval = _Interval(
          'cheapTaskCount',
          measurements.clock.elapsedMicroseconds,
        );
        final row = await db
            .customSelect('SELECT COUNT(*) AS total FROM tasks')
            .getSingle();
        interval.endMicros = measurements.clock.elapsedMicroseconds;
        expect(row.read<int>('total'), 16);
        if (measurements.measuring) measurements.queries.add(interval);
      }

      for (var index = 0; index < 16; index++) {
        await query();
      }
      final bytes = Uint8List(25 * 1024 * 1024);
      for (var index = 0; index < bytes.length; index++) {
        bytes[index] = index % 251;
      }
      final digest = sha256.convert(bytes).toString();
      final results = <Map<String, Object>>[];
      await IOOverrides.runZoned(
        () async {
          for (var iteration = 0; iteration < 3; iteration++) {
            measurements.reset();
            measurements.measuring = true;
            var writing = true;
            final reading = () async {
              while (writing) {
                await query();
                await Future<void>.delayed(Duration.zero);
              }
            }();
            final watch = Stopwatch()..start();
            final path = WorkspacePath.parse('/home/latency-$iteration.bin');
            try {
              final entry = await files.writeBytes(
                const WorkspaceScopeBinding(),
                path,
                bytes,
                mimeType: 'application/octet-stream',
                actor: WorkspaceActor.user,
              );
              expect(entry.sizeBytes, bytes.length);
            } finally {
              watch.stop();
              writing = false;
              await reading;
              measurements.measuring = false;
            }
            expect(measurements.activeTransactions, isEmpty);
            expect(measurements.native, isNotEmpty);
            expect(
              measurements.native.every(
                (interval) => interval.endMicros != null,
              ),
              isTrue,
            );
            expect(
              measurements.transactions.every(
                (interval) => interval.endMicros != null,
              ),
              isTrue,
            );
            final overlappingNative = [
              for (final operation in measurements.native)
                if (measurements.transactions.any(operation.overlaps))
                  operation,
            ];
            if (requireOutsideSql) expect(overlappingNative, isEmpty);
            final nativeQueries = measurements.queries
                .where((query) => measurements.native.any(query.overlaps))
                .toList();
            results.add({
              'iteration': iteration,
              'logicalBytes': bytes.length,
              'writeWallMicros': watch.elapsedMicroseconds,
              'cheapQueriesThroughoutWrite': _latencies(
                measurements.queries.map(
                  (interval) => interval.endMicros! - interval.startMicros,
                ),
              ),
              'cheapQueriesOverlappingActualNativeIo': nativeQueries.isEmpty
                  ? {'samples': 0}
                  : _latencies(
                      nativeQueries.map(
                        (interval) =>
                            interval.endMicros! - interval.startMicros,
                      ),
                    ),
              'nativeIo': measurements.native
                  .map((interval) => interval.toJson())
                  .toList(),
              'driftRequestedTransactionOwnership': measurements.transactions
                  .map((interval) => interval.toJson())
                  .toList(),
              'nativeOperationsOverlappingRequestedSqlOwnership':
                  overlappingNative.length,
            });
            final published = await files.readBytes(
              const WorkspaceScopeBinding(),
              path,
            );
            expect(sha256.convert(published).toString(), digest);
            final journal = await db
                .customSelect(
                  "SELECT COUNT(*) AS present FROM sqlite_master "
                  "WHERE type = 'table' AND name = 'workspace_publication_stages'",
                )
                .getSingle();
            if (journal.read<int>('present') == 1) {
              final debt = await db
                  .customSelect(
                    'SELECT COUNT(*) AS outstanding FROM workspace_publication_stages',
                  )
                  .getSingle();
              expect(debt.read<int>('outstanding'), 0);
            }
          }
        },
        createFile: (path) {
          final native = Zone.root.run(() => File(path));
          return p.isWithin(root.path, path) && path.endsWith('.tmp')
              ? _MeasuredFile(native, measurements)
              : native;
        },
        fseGetType: (path, links) => Zone.root.run(
          () => FileSystemEntity.type(path, followLinks: links),
        ),
        fseGetTypeSync: (path, links) => Zone.root.run(
          () => FileSystemEntity.typeSync(path, followLinks: links),
        ),
        stat: (path) => Zone.root.run(() => FileStat.stat(path)),
        statSync: (path) => Zone.root.run(() => FileStat.statSync(path)),
      );
      // Only synthetic counts and timings are emitted, never paths or contents.
      stdout.writeln(
        'WORKSPACE_PUBLICATION_MEASUREMENTS ${jsonEncode({'variant': variant, 'sourceMustBePinnedByController': true, 'actualNativeIoDelayed': false, 'transactionIntervalsAreCoveringOwnershipRequests': true, 'frameResponsivenessMeasured': false, 'allocatedBytesMeasured': false, 'measurements': results})}',
      );
    } finally {
      await db.close();
      await root.delete(recursive: true);
    }
  });
}
