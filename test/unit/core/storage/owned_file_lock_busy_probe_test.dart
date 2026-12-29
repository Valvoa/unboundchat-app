// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';

// Busy-probe proof for the errno reading after a failed flock.
//
// Off by default, it runs a small smoke. The proof run sets the define (or
// the environment variable of the same name) to the probes per prober:
//   flutter test --no-pub --dart-define=OWNED_FILE_LOCK_BUSY_PROBE_RUNS=2000 \
//     test/unit/core/storage/owned_file_lock_busy_probe_test.dart
// Each probe is a fresh `dart` process, so every child reads errno cold.
const _definedRuns = int.fromEnvironment('OWNED_FILE_LOCK_BUSY_PROBE_RUNS');
const _probers = 3;
const _smokeRunsPerProber = 2;
const _probeTimeout = Duration(seconds: 60);
const _acquireFailed = 'message=Ownership lock acquire failed';

int _runsPerProber() {
  if (_definedRuns > 0) return _definedRuns;
  final fromEnvironment = int.tryParse(
    Platform.environment['OWNED_FILE_LOCK_BUSY_PROBE_RUNS'] ?? '',
  );
  return fromEnvironment != null && fromEnvironment > 0
      ? fromEnvironment
      : _smokeRunsPerProber;
}

sealed class _Probe {
  const _Probe();
}

final class _Busy extends _Probe {
  const _Busy();
}

/// The bug's signature: the acquire failed with a non-busy errno.
final class _Misread extends _Probe {
  const _Misread(this.errno);
  final int errno;
}

/// Any other finished result: listed on its own, never counted as a misread.
final class _Other extends _Probe {
  const _Other(this.description);
  final String description;
}

final class _TimedOut extends _Probe {
  const _TimedOut();
}

final _errnoPattern = RegExp(r'^lock_probe_failed message=.* errno=(-?\d+)$');

_Probe _classify(int exitCode, String stderrText, int busyErrno) {
  if (exitCode == 73) return const _Busy();
  final line = const LineSplitter()
      .convert(stderrText)
      .where((line) => line.startsWith('lock_probe_failed '))
      .firstOrNull;
  final errno = line == null
      ? null
      : int.tryParse(_errnoPattern.firstMatch(line)?.group(1) ?? '');
  if (exitCode == 255 &&
      line != null &&
      line.contains(_acquireFailed) &&
      errno != null &&
      errno != busyErrno) {
    return _Misread(errno);
  }
  return _Other('exit=$exitCode ${line ?? 'no lock_probe_failed line'}');
}

Future<_Probe> _probe(String path, int busyErrno) async {
  final process = await Process.start('dart', [
    'test/fixtures/owned_file_lock_child.dart',
    'probe',
    path,
  ]);
  final stderrText = process.stderr.transform(utf8.decoder).join();
  unawaited(process.stdout.drain<void>());
  final int exitCode;
  try {
    exitCode = await process.exitCode.timeout(_probeTimeout);
  } on TimeoutException {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
    return const _TimedOut();
  }
  return _classify(exitCode, await stderrText, busyErrno);
}

/// Every this many runs a prober prints its running totals, so a run killed
/// from outside still leaves a count of the probes it finished.
const _totalsEvery = 50;

String _totals(List<_Probe> results) =>
    'busy=${results.whereType<_Busy>().length} '
    'misread=${results.whereType<_Misread>().length} '
    'other=${results.whereType<_Other>().length} '
    'timed_out=${results.whereType<_TimedOut>().length}';

Future<List<_Probe>> _prober(int id, int runs, String path, int busy) async {
  final results = <_Probe>[];
  for (var i = 0; i < runs; i++) {
    if (i > 0 && i % _totalsEvery == 0) {
      stdout.writeln('prober $id after $i runs: ${_totals(results)}');
    }
    final result = await _probe(path, busy);
    // Printed at once, so a test timeout still leaves the evidence.
    switch (result) {
      case _Misread(:final errno):
        stdout.writeln('prober $id run $i: MISREAD errno=$errno');
      case _Other(:final description):
        stdout.writeln('prober $id run $i: OTHER $description');
      case _TimedOut():
        stdout.writeln(
          'prober $id run $i: TIMED OUT after ${_probeTimeout.inSeconds}s',
        );
      case _Busy():
        break;
    }
    results.add(result);
  }
  return results;
}

Future<String> _toolLine(String executable, List<String> arguments) async {
  final result = await Process.run(executable, arguments);
  return '${result.stdout}${result.stderr}'.trim();
}

void main() {
  final runs = _runsPerProber();

  test(
    'concurrent cold busy probes beside one holder never misread errno',
    () async {
      // The children use `dart` from PATH: name the binary that ran them.
      stdout.writeln('which dart: ${await _toolLine('which', ['dart'])}');
      stdout.writeln(
        'dart --version: ${await _toolLine('dart', ['--version'])}',
      );
      final root = await Directory.systemTemp.createTemp('owned-lock-probe-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/synthetic.lock');
      final holder = (await OwnedFileLock.tryAcquire(file))!;
      addTearDown(holder.close);
      final busy = Platform.isLinux ? 11 : 35;

      final results = [
        for (final prober in await Future.wait([
          for (var id = 0; id < _probers; id++)
            _prober(id, runs, file.path, busy),
        ]))
          ...prober,
      ];

      final finished = results.where((r) => r is! _TimedOut).toList();
      final misreads = finished.whereType<_Misread>().toList();
      final others = finished.whereType<_Other>().toList();
      final histogram = <int, int>{};
      for (final misread in misreads) {
        histogram.update(misread.errno, (n) => n + 1, ifAbsent: () => 1);
      }
      final summary =
          'probers=$_probers runs_per_prober=$runs '
          'finished=${finished.length} '
          'busy=${finished.whereType<_Busy>().length} '
          'misread=${misreads.length} misread_errno=$histogram '
          'other=${others.length} '
          'timed_out=${results.length - finished.length}';
      stdout.writeln('probe summary: $summary');

      expect(finished, isNotEmpty, reason: summary);
      expect(misreads, isEmpty, reason: summary);
      expect(
        others.map((o) => o.description),
        isEmpty,
        reason: 'not misreads, listed apart: $summary',
      );
    },
    skip: Platform.isLinux || Platform.isMacOS ? false : 'Unix flock only',
    timeout: Timeout(Duration(seconds: 120 + runs * 15)),
  );
}
