// SPDX-License-Identifier: MIT
/// Native search live-heap and frame measurements with the VM service.
///
/// Run with `flutter test --no-pub --enable-vmservice` on this file. Heap
/// totals are live Dart heap snapshots, including measurement and UI overhead;
/// garbage collection can make deltas negative. Frames belong to the headless Flutter test
/// engine and are not physical-device qualification. Compare actual revisions
/// before claiming improvements. Missing measurements fail rather than skip.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' show FramePhase, FrameTiming;

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../test/helpers/native_file_delegate.dart';

final class _LiveHeapProbe {
  _LiveHeapProbe(this.socket, this.isolateId) {
    subscription = socket.listen((message) {
      final response = jsonDecode(message as String) as Map<String, dynamic>;
      final id = response['id'];
      if (id is! String) return;
      final request = pending.remove(id);
      if (request == null) return;
      if (response['error'] != null) {
        request.completeError(StateError('Live heap RPC failed'));
      } else {
        request.complete(response['result'] as Map<String, dynamic>);
      }
    });
  }

  final WebSocket socket;
  final String isolateId;
  late final StreamSubscription<dynamic> subscription;
  final pending = <String, Completer<Map<String, dynamic>>>{};
  int nextId = 0;

  static Future<_LiveHeapProbe> open() async {
    final info = await developer.Service.getInfo();
    final uri = info.serverUri;
    if (uri == null || !uri.isScheme('http') || !uri.host.startsWith('127.')) {
      throw StateError('A loopback VM service is required for this benchmark');
    }
    final websocket = uri.replace(scheme: 'ws', path: '${uri.path}ws');
    final socket = await WebSocket.connect(websocket.toString());
    final isolateId = developer.Service.getIsolateId(Isolate.current);
    if (isolateId == null) {
      await socket.close();
      throw StateError('Actual current isolate identity is required');
    }
    return _LiveHeapProbe(socket, isolateId);
  }

  Future<Map<String, dynamic>> profile() async {
    final id = '${nextId++}';
    final request = Completer<Map<String, dynamic>>();
    pending[id] = request;
    socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': 'getAllocationProfile',
        'params': {'isolateId': isolateId},
      }),
    );
    return request.future.timeout(const Duration(seconds: 10));
  }

  static int bytes(Map<String, dynamic> profile) {
    expect(profile['type'], 'AllocationProfile');
    // Dart3.12.2 reports live objects even for accumulatedSize; use the
    // truthful bytesCurrent field and never infer total allocations.
    // https://github.com/dart-lang/sdk/blob/3.12.2/runtime/vm/class_table.cc
    final members = profile['members'] as List<dynamic>;
    var total = 0;
    for (final member in members.cast<Map<String, dynamic>>()) {
      final value = member['bytesCurrent'];
      expect(value, isA<int>());
      expect(value as int, greaterThanOrEqualTo(0));
      total += value;
    }
    return total;
  }

  Future<void> close() async {
    await socket.close();
    await subscription.cancel();
    expect(pending, isEmpty);
  }
}

final class _NativeReads extends NativeFileDelegate {
  _NativeReads(super.native, this.onRead);
  final void Function() onRead;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) {
    if (mode == FileMode.read) onRead();
    return super.open(mode: mode);
  }

  @override
  Future<Uint8List> readAsBytes() {
    onRead();
    return super.readAsBytes();
  }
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
    child: Text('Synthetic frame $value'),
  );
}

Map<String, Object> _summary(List<int> values) {
  expect(values, isNotEmpty);
  final sorted = List<int>.from(values)..sort();
  int percentile(double fraction) =>
      sorted[(sorted.length * fraction).ceil().clamp(1, sorted.length) - 1];
  return {
    'samples': sorted.length,
    'p50Micros': percentile(.5),
    'p95Micros': percentile(.95),
    'maxMicros': sorted.last,
  };
}

void main() {
  final binding = LiveTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  const variant = String.fromEnvironment(
    'UNBOUND_WORKSPACE_BENCH_VARIANT',
    defaultValue: 'unspecified-source-revision',
  );

  testWidgets('actual live heap counter calibration and native search', (
    tester,
  ) async {
    final probe = await _LiveHeapProbe.open();
    AppDatabase? db;
    Directory? root;
    final frames = <FrameTiming>[];
    final ticks = <int>[];
    void frameTimings(List<FrameTiming> values) => frames.addAll(values);
    binding.addTimingsCallback(frameTimings);
    try {
      await tester.pumpWidget(_Heartbeat(ticks));
      final calibrationBefore = await probe.profile();
      final calibration = List<String>.generate(
        25000,
        (index) =>
            'retained-string-calibration-${index.toString().padLeft(12, '0')}',
      );
      final calibrationAfter = await probe.profile();
      final calibrationBytes =
          _LiveHeapProbe.bytes(calibrationAfter) -
          _LiveHeapProbe.bytes(calibrationBefore);
      expect(calibration.length, 25000);
      expect(calibrationBytes, greaterThan(1000000));

      db = AppDatabase.forTesting(NativeDatabase.memory());
      root = await Directory.systemTemp.createTemp('workspace-search-measure-');
      final storage = WorkspaceStoragePaths(root);
      final store = DriftWorkspaceFileStore(
        db,
        storage,
        legacyProjects: LegacyProjectMountBackend(
          ProjectRepository(db, workspaceStorage: () async => storage),
        ),
      );
      const scope = WorkspaceScopeBinding();
      final measurements = <Map<String, Object>>[];
      for (final lines in [20000, 200000]) {
        final path = WorkspacePath.parse('/home/synthetic-$lines.txt');
        final text = List<String>.generate(
          lines,
          (index) =>
              'line ${index + 1} ${index % 1000 == 0 ? 'MATCH' : 'plain'}',
        ).join('\n');
        final entry = await store.writeBytes(
          scope,
          path,
          Uint8List.fromList(utf8.encode(text)),
          actor: WorkspaceActor.user,
          mimeType: 'text/plain',
        );
        final queries = <Map<String, Object>>[];
        final cohortStarted = developer.Timeline.now;
        for (var iteration = 0; iteration < 3; iteration++) {
          var nativeReads = 0;
          final before = await probe.profile();
          final wall = Stopwatch()..start();
          final hits = await IOOverrides.runZoned(
            () => store.scan(
              scope,
              WorkspaceSearchQuery(
                root: path,
                pattern: '^line.*MATCH',
                target: WorkspaceSearchTarget.content,
                contextLines: 2,
              ),
              maxHits: 501,
            ),
            createFile: (value) {
              final native = Zone.root.run(() => File(value));
              return _isOwnedBlob(value, root!.path)
                  ? _NativeReads(native, () => nativeReads++)
                  : native;
            },
            fseGetType: (value, links) => Zone.root.run(
              () => FileSystemEntity.type(value, followLinks: links),
            ),
            fseGetTypeSync: (value, links) => Zone.root.run(
              () => FileSystemEntity.typeSync(value, followLinks: links),
            ),
            stat: (value) => Zone.root.run(() => FileStat.stat(value)),
            statSync: (value) => Zone.root.run(() => FileStat.statSync(value)),
          );
          wall.stop();
          final after = await probe.profile();
          expect(hits.hits, hasLength(lines ~/ 1000));
          expect(hits.hits.first.line, 1);
          expect(
            hits.hits.first.preview,
            'line 1 MATCH\nline 2 plain\nline 3 plain',
          );
          expect(hits.hits.last.line, lines - 999);
          expect(hits.truncated, false);
          expect(nativeReads, 1);
          expect((await store.stat(scope, path))?.fileUuid, entry.fileUuid);
          final page = await store.readText(
            scope,
            path,
            offset: lines - 29,
            limit: 30,
          );
          expect(page.startLine, lines - 29);
          expect(page.endLine, lines);
          expect(page.totalLines, lines);
          expect(page.text.split('\n').last, 'line $lines plain');
          queries.add({
            'iteration': iteration,
            'wallMicros': wall.elapsedMicroseconds,
            'dartLiveHeapDeltaBytes':
                _LiveHeapProbe.bytes(after) - _LiveHeapProbe.bytes(before),
            'physicalNativeReadsPerSearch': nativeReads,
          });
        }
        final cohortEnded = developer.Timeline.now;
        // Engine timing batches arrive after raster; retain actual timestamps
        // and select this cohort rather than assigning arrival time to frames.
        await Future<void>.delayed(const Duration(seconds: 1));
        final cohortFrames = frames.where((frame) {
          final time = frame.timestampInMicroseconds(FramePhase.vsyncStart);
          return time >= cohortStarted && time <= cohortEnded;
        }).toList();
        final cohortTicks = ticks
            .where((t) => t >= cohortStarted && t <= cohortEnded)
            .toList();
        expect(cohortFrames, isNotEmpty);
        expect(cohortTicks.length, greaterThan(1));
        measurements.add({
          'lines': lines,
          'queries': queries,
          'headlessEngineBuildDurations': _summary(
            cohortFrames.map((f) => f.buildDuration.inMicroseconds).toList(),
          ),
          'headlessEngineRasterDurations': _summary(
            cohortFrames.map((f) => f.rasterDuration.inMicroseconds).toList(),
          ),
          'liveHeartbeatIntervals': _summary([
            for (var i = 1; i < cohortTicks.length; i++)
              cohortTicks[i] - cohortTicks[i - 1],
          ]),
        });
      }
      stdout.writeln(
        'WORKSPACE_SEARCH_HEAP_FRAME_MEASUREMENTS ${jsonEncode({'variant': variant, 'calibrationDartLiveHeapDeltaBytes': calibrationBytes, 'measurements': measurements, 'limitations': 'Actual native SQLite/file reads and headless live Flutter engine frames. Live Dart heap includes profiler and heartbeat overhead; deltas can be negative after garbage collection and do not measure total allocations. Native allocations and physical device performance are not measured. No paired baseline or improvement claim.'})}',
      );
    } finally {
      binding.removeTimingsCallback(frameTimings);
      await tester.pumpWidget(const SizedBox.shrink());
      await db?.close();
      if (root != null) await root.delete(recursive: true);
      await probe.close();
    }
  });
}

bool _isOwnedBlob(String path, String root) =>
    path.startsWith('$root${Platform.pathSeparator}') && path.endsWith('.blob');
