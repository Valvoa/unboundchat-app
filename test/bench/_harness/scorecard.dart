// SPDX-License-Identifier: MIT
// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class BenchScoreRow {
  const BenchScoreRow({
    required this.id,
    required this.family,
    required this.machinePass,
    required this.machineFailures,
    required this.notes,
    required this.judgeScoreAvg,
    required this.verdict,
    required this.promptTokens,
    required this.completionTokens,
    required this.costUsd,
    required this.wallMs,
    required this.iterations,
    this.mode = 'semi_autonomous',
    this.stubbed = false,
    this.browserActions = 0,
    this.approvalsSimulated = 0,
  });

  final String id;
  final String family;
  final bool machinePass;
  final List<String> machineFailures;
  final List<String> notes;
  final double judgeScoreAvg;
  final String verdict;
  final int promptTokens;
  final int completionTokens;
  final double? costUsd;
  final int wallMs;
  final int iterations;
  final String mode;
  final bool stubbed;
  final int browserActions;
  final int approvalsSimulated;

  Map<String, Object?> toJson() => {
    'id': id,
    'family': family,
    'machinePass': machinePass,
    'machineFailures': machineFailures,
    'notes': notes,
    'judgeScoreAvg': judgeScoreAvg,
    'verdict': verdict,
    'promptTokens': promptTokens,
    'completionTokens': completionTokens,
    'costUsd': costUsd,
    'wallMs': wallMs,
    'iterations': iterations,
    'mode': mode,
    'stubbed': stubbed,
    'browserActions': browserActions,
    'approvalsSimulated': approvalsSimulated,
  };
}

class BenchScorecard {
  final rows = <BenchScoreRow>[];

  void recordOutcome(BenchScoreRow row) {
    rows.add(row);
    print(
      'BENCH ${row.id}: judge verdict=${row.verdict}, '
      'score=${row.judgeScoreAvg.toStringAsFixed(2)}',
    );
    if (!row.machinePass) {
      throw TestFailure(
        'Bench task ${row.id} failed: ${row.machineFailures.join('; ')}',
      );
    }
  }

  Future<File> write() async {
    final aggregate = _aggregateRows(rows);
    final familyAggregates = _aggregateFamilies(rows);
    final baseline = await _loadBaseline();
    final deltas = baseline == null
        ? null
        : _buildDeltas(
            baseline: baseline,
            aggregate: aggregate,
            familyAggregates: familyAggregates,
          );
    final runStamp = Platform.environment['BENCH_RUN_ID']?.trim();
    final stamp = runStamp != null && runStamp.isNotEmpty
        ? _safeStamp(runStamp)
        : DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
    final directory = await Directory(
      p.join('reports', 'agent_bench'),
    ).create(recursive: true);
    final file = File(p.join(directory.path, 'scorecard_$stamp.json'));
    final scorecard = <String, Object>{
      'tasks': rows.map((row) => row.toJson()).toList(),
      'aggregate': aggregate,
      'familyAggregates': familyAggregates,
      'deltas': ?deltas,
    };
    final encoded = const JsonEncoder.withIndent('  ').convert(scorecard);
    await file.writeAsString(encoded);
    if (Platform.environment['BENCH_WRITE_BASELINE']?.trim() == '1') {
      await File(
        p.join(directory.path, 'baseline.json'),
      ).writeAsString(encoded);
    }
    _printTable(file.path, baseline: baseline, deltas: deltas);
    final failedIds = rows
        .where((row) => !row.machinePass)
        .map((row) => row.id)
        .toList();
    if (failedIds.isNotEmpty) {
      throw StateError(
        'Machine checks failed for ${failedIds.length} task(s): '
        '${failedIds.join(', ')}',
      );
    }
    return file;
  }

  Map<String, Object> _aggregateRows(Iterable<BenchScoreRow> source) {
    final selected = source.toList();
    final taskCount = selected.length;
    final machinePasses = selected.where((row) => row.machinePass).length;
    final judgeTotal = selected.fold<double>(
      0,
      (total, row) => total + row.judgeScoreAvg,
    );
    final knownCosts = selected.where((row) => row.costUsd != null);
    final totalCost = knownCosts.fold<double>(
      0,
      (total, row) => total + row.costUsd!,
    );
    final totalWall = selected.fold<int>(0, (total, row) => total + row.wallMs);
    return {
      'taskCount': taskCount,
      'machinePassRate': taskCount == 0 ? 0 : machinePasses / taskCount,
      'judgeAvg': taskCount == 0 ? 0 : judgeTotal / taskCount,
      'totalCostUsd': totalCost,
      'unavailableCostCount': taskCount - knownCosts.length,
      'totalWallMs': totalWall,
    };
  }

  Map<String, Object> _aggregateFamilies(Iterable<BenchScoreRow> source) {
    final families = <String>{for (final row in source) row.family}.toList()
      ..sort();
    return {
      for (final family in families)
        family: _aggregateRows(source.where((row) => row.family == family)),
    };
  }

  Future<_BenchBaseline?> _loadBaseline() async {
    final path = Platform.environment['BENCH_BASELINE']?.trim();
    if (path == null || path.isEmpty) return null;
    try {
      final file = File(path);
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map<String, dynamic>) return null;
      final aggregate = _metricsFromJson(decoded['aggregate']);
      if (aggregate == null) return null;
      final families = _baselineFamilies(decoded);
      return _BenchBaseline(
        path: file.path,
        aggregate: aggregate,
        families: families,
      );
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  Map<String, _BenchMetrics> _baselineFamilies(Map<String, dynamic> decoded) {
    final fromAggregates = decoded['familyAggregates'];
    if (fromAggregates is Map) {
      final result = <String, _BenchMetrics>{};
      for (final entry in fromAggregates.entries) {
        final metrics = _metricsFromJson(entry.value);
        if (metrics != null) result[entry.key.toString()] = metrics;
      }
      return result;
    }

    final tasks = decoded['tasks'];
    if (tasks is! List) return const {};
    final grouped = <String, List<BenchScoreRow>>{};
    for (final task in tasks) {
      if (task is! Map) continue;
      final family = task['family'];
      final machinePass = task['machinePass'];
      final judgeScore = task['judgeScoreAvg'];
      final cost = task['costUsd'];
      final wall = task['wallMs'];
      if (family is! String ||
          machinePass is! bool ||
          judgeScore is! num ||
          (cost != null && cost is! num) ||
          wall is! num) {
        continue;
      }
      grouped
          .putIfAbsent(family, () => [])
          .add(
            BenchScoreRow(
              id: '',
              family: family,
              machinePass: machinePass,
              machineFailures: const [],
              notes: const [],
              judgeScoreAvg: judgeScore.toDouble(),
              verdict: '',
              promptTokens: 0,
              completionTokens: 0,
              costUsd: (cost as num?)?.toDouble(),
              wallMs: wall.toInt(),
              iterations: 0,
            ),
          );
    }
    return {
      for (final entry in grouped.entries)
        entry.key: _BenchMetrics.fromJson(_aggregateRows(entry.value)),
    };
  }

  _BenchMetrics? _metricsFromJson(Object? value) {
    return value is Map ? _BenchMetrics.fromJson(value) : null;
  }

  Map<String, Object> _buildDeltas({
    required _BenchBaseline baseline,
    required Map<String, Object> aggregate,
    required Map<String, Object> familyAggregates,
  }) {
    final currentAggregate = _BenchMetrics.fromJson(aggregate);
    final familyDeltas = <String, Object>{};
    for (final entry in familyAggregates.entries) {
      final previous = baseline.families[entry.key];
      final current = _metricsFromJson(entry.value);
      if (previous != null && current != null) {
        familyDeltas[entry.key] = current.deltaFrom(previous);
      }
    }
    return {
      'baselinePath': baseline.path,
      'aggregate': currentAggregate.deltaFrom(baseline.aggregate),
      'families': familyDeltas,
    };
  }

  String _safeStamp(String value) {
    return value.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
  }

  void _printTable(
    String path, {
    required _BenchBaseline? baseline,
    required Map<String, Object>? deltas,
  }) {
    print('AGENT BENCH SCORECARD');
    print(
      'task                         family        machine judge cost      wall',
    );
    for (final row in rows) {
      final cost = row.costUsd == null
          ? 'n/a'.padLeft(8)
          : '\$${row.costUsd!.toStringAsFixed(4).padLeft(7)}';
      print(
        '${row.id.padRight(28).substring(0, 28)} '
        '${row.family.padRight(13).substring(0, 13)} '
        '${(row.machinePass ? "PASS" : "FAIL").padRight(7)} '
        '${row.judgeScoreAvg.toStringAsFixed(2).padLeft(5)} '
        '$cost '
        '${row.wallMs.toString().padLeft(7)}ms',
      );
    }
    if (baseline != null && deltas != null) {
      print('BASELINE DELTAS (${baseline.path})');
      print('scope             machine    judge       cost       wall');
      _printDeltaRow('aggregate', deltas['aggregate']);
      final families = deltas['families'];
      if (families is Map) {
        for (final entry in families.entries) {
          _printDeltaRow(entry.key.toString(), entry.value);
        }
      }
    }
    print('Wrote $path');
  }

  void _printDeltaRow(String label, Object? value) {
    if (value is! Map) return;
    final machine = value['machinePassRate'] as num;
    final judge = value['judgeAvg'] as num;
    final cost = value['totalCostUsd'] as num;
    final wall = value['totalWallMs'] as num;
    print(
      '${label.padRight(17).substring(0, 17)} '
      '${_signed(machine.toDouble(), 3).padLeft(8)} '
      '${_signed(judge.toDouble(), 3).padLeft(8)} '
      '${_signed(cost.toDouble(), 4).padLeft(10)} '
      '${_signed(wall.toDouble(), 0).padLeft(10)}ms',
    );
  }

  String _signed(double value, int fractionDigits) {
    final prefix = value >= 0 ? '+' : '';
    return '$prefix${value.toStringAsFixed(fractionDigits)}';
  }
}

class _BenchBaseline {
  const _BenchBaseline({
    required this.path,
    required this.aggregate,
    required this.families,
  });

  final String path;
  final _BenchMetrics aggregate;
  final Map<String, _BenchMetrics> families;
}

class _BenchMetrics {
  const _BenchMetrics({
    required this.machinePassRate,
    required this.judgeAvg,
    required this.totalCostUsd,
    required this.totalWallMs,
  });

  factory _BenchMetrics.fromJson(Map value) {
    final machinePassRate = value['machinePassRate'];
    final judgeAvg = value['judgeAvg'];
    final totalCostUsd = value['totalCostUsd'];
    final totalWallMs = value['totalWallMs'];
    if (machinePassRate is! num ||
        judgeAvg is! num ||
        totalCostUsd is! num ||
        totalWallMs is! num) {
      throw const FormatException('Scorecard metrics are incomplete.');
    }
    return _BenchMetrics(
      machinePassRate: machinePassRate.toDouble(),
      judgeAvg: judgeAvg.toDouble(),
      totalCostUsd: totalCostUsd.toDouble(),
      totalWallMs: totalWallMs.toInt(),
    );
  }

  final double machinePassRate;
  final double judgeAvg;
  final double totalCostUsd;
  final int totalWallMs;

  Map<String, Object> deltaFrom(_BenchMetrics baseline) => {
    'machinePassRate': machinePassRate - baseline.machinePassRate,
    'judgeAvg': judgeAvg - baseline.judgeAvg,
    'totalCostUsd': totalCostUsd - baseline.totalCostUsd,
    'totalWallMs': totalWallMs - baseline.totalWallMs,
  };
}
