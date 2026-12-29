// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

// Metadata-only latency experiment: 60 new rows of each runtime type, ordered
// by type as pushPhase does. Every read/write response costs 100 simulated ms.
// Blob transfer, encryption, SQLite and scheduler gaps are deliberately excluded.
// The production concurrency contract is exercised separately in
// runtime_v2_push_concurrency_test.dart; this model also runs the retired
// eight-worker metadata policy (workspace files were already serial) without changing the shipping queue's concurrency.
const _types = [
  'project',
  'agent_skill',
  'agent_skill_file',
  'task',
  'workspace_file',
];
const _latency = Duration(milliseconds: 100);

class _Row {
  _Row(this.type, this.id);
  final String type;
  final int id;
}

class _LatencyServer {
  _LatencyServer({required this.refuseConcurrentWrites});
  final bool refuseConcurrentWrites;
  final rows = <(String, int)>{};
  int calls = 0;
  int refusals = 0;
  bool writing = false;

  Future<bool> read(_Row row) async {
    calls++;
    await Future<void>.delayed(_latency);
    return rows.contains((row.type, row.id));
  }

  Future<bool> write(_Row row) async {
    calls++;
    // The account lock belongs to the transaction, not to the network response.
    // Model it held for the whole write RTT; losers still receive a response
    // after the same fixed latency. No failed attempt is silently retried here.
    final refused = refuseConcurrentWrites && writing;
    if (!refused) writing = true;
    await Future<void>.delayed(_latency);
    if (refused) {
      refusals++;
      return false;
    }
    rows.add((row.type, row.id));
    writing = false;
    return true;
  }
}

class _Measurement {
  _Measurement(this.elapsed, this.calls, this.refusals, this.cycles);
  final Duration elapsed;
  final int calls;
  final int refusals;
  final int cycles;
}

Future<_Measurement> _measure(
  WidgetTester tester,
  int concurrency,
  bool admission,
) async {
  final started = tester.binding.clock.now();
  final server = _LatencyServer(refuseConcurrentWrites: admission);
  final pending = [
    for (final type in _types)
      for (var id = 0; id < 60; id++) _Row(type, id),
  ];
  var cycles = 0;
  Duration? completedAt;
  Future<void> sync() async {
    while (pending.isNotEmpty) {
      cycles++;
      for (final type in _types) {
        final page = pending.where((row) => row.type == type).toList();
        var next = 0;
        Future<void> worker() async {
          while (next < page.length) {
            final row = page[next++];
            final exists = await server.read(row);
            if (!exists && !await server.write(row)) continue;
            expectSync(await server.read(row), isTrue);
            pending.remove(row);
          }
        }

        final workers = type == 'workspace_file' ? 1 : concurrency;
        await Future.wait([for (var i = 0; i < workers; i++) worker()]);
      }
    }
    completedAt = tester.binding.clock.now().difference(started);
  }

  unawaited(sync());
  await tester.pump();
  await tester.pump(const Duration(hours: 1));
  expect(completedAt, isNotNull);
  expect(server.rows, hasLength(300));
  return _Measurement(completedAt!, server.calls, server.refusals, cycles);
}

void main() {
  testWidgets(
    '300 metadata rows: sequential versus eight workers, with admission',
    (tester) async {
      final serial = await _measure(tester, 1, false);
      final parallel = await _measure(tester, 8, false);
      final serialAdmitted = await _measure(tester, 1, true);
      final parallelAdmitted = await _measure(tester, 8, true);
      expect(serial.calls, 900);
      expect(serial.elapsed, const Duration(seconds: 90));
      expect(parallel.calls, 900);
      expect(parallel.elapsed, const Duration(milliseconds: 27600));
      expect(serialAdmitted.calls, serial.calls);
      expect(serialAdmitted.elapsed, serial.elapsed);
      expect(serialAdmitted.refusals, 0);
      expect(parallelAdmitted.calls, 3612);
      expect(parallelAdmitted.refusals, 1356);
      expect(parallelAdmitted.cycles, 20);
      expect(parallelAdmitted.elapsed, const Duration(seconds: 74));
      expect(
        serialAdmitted.elapsed - parallelAdmitted.elapsed,
        const Duration(seconds: 16),
      );
    },
  );
}
