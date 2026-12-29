// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:unboundchat/services/icon_classifier/icon_model.dart';

/// Measures the actual asset with the same fixed multilingual workload each run.
/// An optional path permits a before/after comparison without swapping assets.
void main(List<String> args) {
  if (args.length > 1) throw ArgumentError('Expected at most one asset path');
  final path = args.isEmpty
      ? 'assets/models/conversation_icons.bin'
      : args.single;
  final watch = Stopwatch()..start();
  final bytes = File(path).readAsBytesSync();
  final model = ConversationIconModel.fromBytes(bytes);
  model.predict('warmup');
  final loadMs = watch.elapsedMicroseconds / 1000;
  const titles = [
    'Бухгалтерия',
    'Vacation in Rome',
    '日本の旅行計画',
    'Réparer mon ordinateur',
    'إعداد ميزانية المنزل',
    'ครอบครัวและวันหยุด',
    'नए घर का बजट',
    '회계와 세금',
    'Usporedba računa za struju',
  ];
  for (var i = 0; i < 1000; i++) {
    model.predict(titles[i % titles.length]);
  }
  final timings = <int>[];
  final total = Stopwatch()..start();
  for (var i = 0; i < 10000; i++) {
    watch.reset();
    model.predict(titles[i % titles.length]);
    timings.add(watch.elapsedMicroseconds);
  }
  final meanMs = total.elapsedMicroseconds / 10000000;
  timings.sort();
  final baseline =
      jsonDecode(
            File(
              'tool/icon_classifier/data/round5_baseline_benchmark.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;
  final noWorse =
      loadMs <= (baseline['loadMs'] as num) &&
      meanMs <= (baseline['meanMs'] as num) &&
      timings[9500] / 1000 <= (baseline['p95Ms'] as num);
  final report = {
    'asset': path,
    'assetSha256': sha256.convert(bytes).toString(),
    'baselineRound4': baseline,
    'noWorse': noWorse,
    'bytes': bytes.length,
    'loadMs': loadMs,
    'meanMs': meanMs,
    'p50Ms': timings[5000] / 1000,
    'p95Ms': timings[9500] / 1000,
    'maxMs': timings.last / 1000,
    'samples': timings.length,
    'runtime': Platform.version,
    'os': Platform.operatingSystem,
  };
  File('tool/icon_classifier/data/benchmark.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(report)}\n',
  );
  stdout.writeln(
    'BENCHMARK noWorse=$noWorse bytes=${bytes.length} loadMs=$loadMs '
    'meanMs=$meanMs p95Ms=${report['p95Ms']} maxMs=${report['maxMs']}',
  );
}
