// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/chat/domain/conversation_icon_catalog.dart';
import 'package:unboundchat/services/icon_classifier/icon_model.dart';
import 'data.dart';
import 'evaluation.dart';

void main(List<String> args) {
  final watch = Stopwatch()..start();
  final bytes = File('assets/models/conversation_icons.bin').readAsBytesSync();
  final model = ConversationIconModel.fromBytes(bytes);
  model.predict('warmup');
  final loadMs = watch.elapsedMicroseconds / 1000;
  final rows = readIconDataset();
  final test = rows.where((r) => r.split == 'test').toList();
  for (final row in test.take(1000)) {
    model.predict(row.title);
  }
  final times = <double>[];
  final count = math.min(5000, test.length);
  for (var i = 0; i < count; i++) {
    final timer = Stopwatch()..start();
    model.predict(test[i * test.length ~/ count].title);
    times.add(timer.elapsedMicroseconds / 1000);
  }
  times.sort();
  final synonymBytes = File(
    'tool/icon_classifier/data/acceptable_icons.json',
  ).readAsBytesSync();
  final declared = jsonDecode(utf8.decode(synonymBytes)) as Map;
  final groups = (declared['groups'] as List)
      .map((g) => (g as List).cast<String>())
      .toList();
  if (groups
      .expand((g) => g)
      .any((k) => ConversationIconCatalog.byKey(k) == null)) {
    throw StateError('Unknown acceptable icon');
  }
  final report = evaluateIconModel(model, rows, acceptableGroups: groups);
  final manifest =
      jsonDecode(
            File('tool/icon_classifier/data/manifest.json').readAsStringSync(),
          )
          as Map;
  final samples = [
    for (final sample in manifest['samplesRound3'] as List)
      test.singleWhere(
        (r) =>
            r.cohort == sample['cohort'] &&
            r.locale == sample['locale'] &&
            r.key == sample['expected'] &&
            r.title == sample['title'],
      ),
  ];
  final baseline = <String, ({double top1, double top3})>{};
  final round2 = File(
    'tool/icon_classifier/round2-report.md',
  ).readAsStringSync();
  for (final match in RegExp(
    r'^\| ([a-zA-Z_]+) \| \d+ \| ([\d.]+) \| ([\d.]+) \|',
    multiLine: true,
  ).allMatches(round2)) {
    baseline.putIfAbsent(
      match[1]!,
      () => (
        top1: double.parse(match[2]!) / 100,
        top3: double.parse(match[3]!) / 100,
      ),
    );
  }
  if (baseline.length != 31) throw StateError('Incomplete round-2 baseline');
  final oldReport = report['oldFrozenTopical'] as Map;
  final old = oldReport['overall'] as Map;
  final regression = {
    for (final entry in baseline.entries)
      entry.key: () {
        final current = (oldReport['perLanguage'] as Map)[entry.key] as Map;
        return {
          'round2Top1': entry.value.top1,
          'round2Top3': entry.value.top3,
          'top1DeltaPoints':
              100 * ((current['top1'] as num) - entry.value.top1),
          'top3DeltaPoints':
              100 * ((current['top3'] as num) - entry.value.top3),
        };
      }(),
  };
  final regressions = regression.entries
      .where(
        (e) =>
            e.value['top1DeltaPoints']! < -3 ||
            e.value['top3DeltaPoints']! < -3,
      )
      .map((e) => e.key)
      .toList();
  final meets =
      (old['top1'] as num) >= 0.64 &&
      (old['top3'] as num) >= 0.80 &&
      regressions.isEmpty;
  final coverageComplete = manifest['coverageComplete'] == true;
  final p95 = times[(times.length * 0.95).floor()];
  // Round 4's measured test workload is the comparison, not its looser caps.
  final performance =
      bytes.length <= ConversationIconModel.maximumBytes &&
      loadMs <= 173.829 &&
      p95 <= 0.185;
  report.addAll({
    'dataCoverageComplete': coverageComplete,
    'assetBytes': bytes.length,
    'loadMs': loadMs,
    'temperature': model.temperature,
    'shipBar': {
      'targetMet': meets,
      'oldTop1Minimum': 0.64,
      'oldTop3Minimum': 0.80,
      'maximumLocaleDropPoints': 3,
      'maximumAssetBytes': ConversationIconModel.maximumBytes,
      'sizeMet': bytes.length <= ConversationIconModel.maximumBytes,
      'performanceMet': performance,
      'round4LoadMs': 173.829,
      'round4P95Ms': 0.185,
      'regressedLocales': regressions,
      'perLocaleVsRound2': regression,
    },
    'latency': {
      'samples': times.length,
      'meanMs': times.reduce((a, b) => a + b) / times.length,
      'p50Ms': times[times.length ~/ 2],
      'p95Ms': p95,
      'maxMs': times.last,
    },
    'runtime': Platform.version,
    'os': Platform.operatingSystem,
    'data':
        'Synthetic only. Round-4 corpus and all splits unchanged; no generation. Trials and checkpoints selected using validation only. One final test evaluation.',
    'acceptableSetsSha256': sha256.convert(synonymBytes).toString(),
    'sampleTitles': [
      for (final row in samples)
        () {
          final p = model.predict(row.title);
          return {
            'cohort': row.cohort,
            'locale': row.locale,
            'title': row.title,
            'expected': row.key,
            'predicted': ConversationIconCatalog.entries[p.classIndex].key,
            'top3': p.ranked
                .map((i) => ConversationIconCatalog.entries[i].key)
                .toList(),
            'confidenceBucket': p.confidenceBucket,
          };
        }(),
    ],
  });
  File('tool/icon_classifier/data/evaluation.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(report)}\n',
  );
  final overall = report['overall'] as Map;
  stdout.writeln(
    'EVALUATED targetMet=$meets performanceMet=$performance bytes=${bytes.length} oldTop1=${old['top1']} oldTop3=${old['top3']} lunaTop1=${(report['lunaTest'] as Map)['overall']['top1']} lunaTop3=${(report['lunaTest'] as Map)['overall']['top3']} category=${overall['category']} acceptable=${overall['acceptable']} loadMs=$loadMs p95Ms=$p95',
  );
}
