// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../bench/_harness/scorecard.dart';

void main() {
  test('mixed machine results save every row before failing', () async {
    final rows = [_row('passing'), _row('wrong-artifact', machinePass: false)];
    final result = await _writeInChild(rows);
    expect(result.report['tasks'], rows.map((row) => row.toJson()).toList());
    expect(result.exitCode, isNot(0), reason: result.output);
    expect(result.output, contains('1 task(s): wrong-artifact'));
    expect(result.output, isNot(contains('private failure detail')));
  });

  test('harness error row saves its report before failing', () async {
    const row = BenchScoreRow(
      id: 'harness-error',
      family: 'offline',
      machinePass: false,
      machineFailures: [
        'Harness/run error: StateError: private failure detail',
      ],
      notes: [],
      judgeScoreAvg: 0,
      verdict: 'fail',
      promptTokens: 0,
      completionTokens: 0,
      costUsd: null,
      wallMs: 5,
      iterations: 0,
    );
    final result = await _writeInChild([row]);
    expect(result.report['tasks'], [row.toJson()]);
    expect(result.exitCode, isNot(0), reason: result.output);
    expect(result.output, contains('1 task(s): harness-error'));
    expect(result.output, isNot(contains('private failure detail')));
  });

  test(
    'awaited teardown fails the Flutter test process after saving',
    () async {
      final row = _row('teardown-failure', machinePass: false);
      final result = await _writeInChild([row], flutterTeardown: true);
      expect(result.report['tasks'], [row.toJson()]);
      expect(result.exitCode, isNot(0), reason: result.output);
      expect(result.output, contains('(tearDownAll)'));
      expect(result.output, contains('1 task(s): teardown-failure'));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('machine passes allow judge failure and unknown cost', () async {
    final result = await _writeInChild([_row('judge-fail', costUsd: null)]);
    expect(result.exitCode, 0, reason: result.output);
    expect(result.report, {
      'tasks': [
        {
          'id': 'judge-fail',
          'family': 'offline',
          'machinePass': true,
          'machineFailures': [],
          'notes': ['fixture note'],
          'judgeScoreAvg': 1.0,
          'verdict': 'fail',
          'promptTokens': 2,
          'completionTokens': 3,
          'costUsd': null,
          'wallMs': 5,
          'iterations': 1,
          'mode': 'semi_autonomous',
          'stubbed': false,
          'browserActions': 0,
          'approvalsSimulated': 0,
        },
      ],
      'aggregate': {
        'taskCount': 1,
        'machinePassRate': 1.0,
        'judgeAvg': 1.0,
        'totalCostUsd': 0.0,
        'unavailableCostCount': 1,
        'totalWallMs': 5,
      },
      'familyAggregates': {
        'offline': {
          'taskCount': 1,
          'machinePassRate': 1.0,
          'judgeAvg': 1.0,
          'totalCostUsd': 0.0,
          'unavailableCostCount': 1,
          'totalWallMs': 5,
        },
      },
    });
  });
}

BenchScoreRow _row(
  String id, {
  bool machinePass = true,
  double? costUsd = 0.01,
}) {
  return BenchScoreRow(
    id: id,
    family: 'offline',
    machinePass: machinePass,
    machineFailures: machinePass ? const [] : const ['private failure detail'],
    notes: const ['fixture note'],
    judgeScoreAvg: 1,
    verdict: 'fail',
    promptTokens: 2,
    completionTokens: 3,
    costUsd: costUsd,
    wallMs: 5,
    iterations: 1,
  );
}

Future<({int exitCode, String output, Map<String, dynamic> report})>
_writeInChild(List<BenchScoreRow> rows, {bool flutterTeardown = false}) async {
  final root = Directory.current;
  final configFile = File.fromUri(
    root.uri.resolve('.dart_tool/package_config.json'),
  );
  final config =
      jsonDecode(await configFile.readAsString()) as Map<String, dynamic>;
  final packages = config['packages'] as List<dynamic>;
  for (final package in packages.cast<Map<String, dynamic>>()) {
    package['rootUri'] = configFile.uri
        .resolve(package['rootUri'] as String)
        .toString();
  }
  final flutterRoot = Uri.parse(config['flutterRoot'] as String);
  final flutterDirectory = Directory.fromUri(flutterRoot);
  final suffix = Platform.isWindows ? '.bat' : '';
  final dart =
      '${flutterDirectory.path}/bin/cache/dart-sdk/bin/dart'
      '${Platform.isWindows ? '.exe' : ''}';
  final temp = await Directory.systemTemp.createTemp('bench-scorecard-');
  try {
    final configCopy = File('${temp.path}/.dart_tool/package_config.json');
    await configCopy.parent.create();
    packages.add({
      'name': 'bench_scorecard_fixture',
      'rootUri': temp.uri.toString(),
      'packageUri': 'lib/',
      'languageVersion': '3.9',
    });
    await configCopy.writeAsString(jsonEncode(config));
    final graph =
        jsonDecode(
              await File.fromUri(
                root.uri.resolve('.dart_tool/package_graph.json'),
              ).readAsString(),
            )
            as Map<String, dynamic>;
    graph['roots'] = ['bench_scorecard_fixture'];
    (graph['packages'] as List<dynamic>).add({
      'name': 'bench_scorecard_fixture',
      'version': '0.0.0',
      'dependencies': <String>[],
      'devDependencies': ['flutter_test'],
    });
    await File(
      '${temp.path}/.dart_tool/package_graph.json',
    ).writeAsString(jsonEncode(graph));
    // Keep the child free of app assets, plugins, and native build hooks.
    final package = packages.cast<Map<String, dynamic>>().singleWhere(
      (package) => package['name'] == 'unboundchat',
    );
    await File('${temp.path}/pubspec.yaml').writeAsString(
      'name: bench_scorecard_fixture\n'
      'environment:\n'
      '  sdk: ">=${package['languageVersion']}.0 <4.0.0"\n'
      'dev_dependencies:\n'
      '  flutter_test:\n'
      '    sdk: flutter\n',
    );
    final writer = root.uri.resolve('test/bench/_harness/scorecard.dart');
    final rowData = jsonEncode(
      jsonEncode(rows.map((row) => row.toJson()).toList()),
    );
    final fixture = File('${temp.path}/scorecard_fixture_test.dart');
    await fixture.writeAsString("""
import 'dart:convert';
import '$writer';
${flutterTeardown ? "import 'package:test/test.dart';" : ''}

${flutterTeardown ? 'void main() {' : 'Future<void> main() async {'}
  final card = BenchScorecard();
  for (final row in jsonDecode($rowData) as List) {
    card.rows.add(BenchScoreRow(
      id: row['id'] as String,
      family: row['family'] as String,
      machinePass: row['machinePass'] as bool,
      machineFailures: (row['machineFailures'] as List).cast<String>(),
      notes: (row['notes'] as List).cast<String>(),
      judgeScoreAvg: (row['judgeScoreAvg'] as num).toDouble(),
      verdict: row['verdict'] as String,
      promptTokens: row['promptTokens'] as int,
      completionTokens: row['completionTokens'] as int,
      costUsd: (row['costUsd'] as num?)?.toDouble(),
      wallMs: row['wallMs'] as int,
      iterations: row['iterations'] as int,
    ));
  }
  ${flutterTeardown ? "test('fixture task', () {}); tearDownAll(() async {" : ''}
  await card.write();
  ${flutterTeardown ? '});' : ''}
}
""");
    final environment = Map<String, String>.of(Platform.environment)
      ..remove('BENCH_WRITE_BASELINE')
      ..remove('BENCH_BASELINE')
      ..remove('OPENROUTER_API_KEY')
      ..remove('BENCH_OPENROUTER_KEY')
      ..['BENCH_RUN_ID'] = 'offline';
    final child = await Process.run(
      flutterTeardown ? '${flutterDirectory.path}/bin/flutter$suffix' : dart,
      flutterTeardown
          ? ['test', '--no-pub', '--reporter=expanded', fixture.path]
          : ['--packages=${configCopy.path}', fixture.path],
      workingDirectory: temp.path,
      environment: environment,
      includeParentEnvironment: false,
    );
    final output = '${child.stdout}\n${child.stderr}';
    final reports = Directory('${temp.path}/reports/agent_bench');
    expect(reports.existsSync(), isTrue, reason: output);
    final files = reports.listSync().whereType<File>().toList();
    expect(files.map((file) => file.uri.pathSegments.last), [
      'scorecard_offline.json',
    ], reason: output);
    expect(
      output,
      contains(
        'Wrote ${p.join('reports', 'agent_bench', 'scorecard_offline.json')}',
      ),
    );
    return (
      exitCode: child.exitCode,
      output: output,
      report:
          jsonDecode(await files.single.readAsString()) as Map<String, dynamic>,
    );
  } finally {
    await temp.delete(recursive: true);
  }
}
