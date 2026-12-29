// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'log_hygiene/rules.dart';

void main(List<String> arguments) {
  final unknown = arguments
      .where((argument) => argument != '--json' && argument != '--detail')
      .toList();
  if (unknown.isNotEmpty ||
      (arguments.contains('--json') && arguments.contains('--detail'))) {
    stderr.writeln(
      'Usage: dart run tool/check_log_hygiene.dart [--json | --detail]',
    );
    exitCode = 64;
    return;
  }

  try {
    final report = analyzeLogHygiene(libRoot: Directory('lib'));
    final baselines = loadLogHygieneBaselines(
      File('tool/thresholds_baseline.json'),
      allowOtherMetrics: true,
    );
    final hasRegression = logHygieneMetricNames.any(
      (metric) => report.countFor(metric) > baselines.valueFor(metric),
    );

    if (arguments.contains('--json')) {
      stdout.writeln(
        jsonEncode({
          'metrics': [
            for (final metric in logHygieneMetricNames)
              {
                'name': metric,
                'count': report.countFor(metric),
                'baseline': baselines.valueFor(metric),
                'sites': [
                  for (final violation in report.violationsFor(metric))
                    violation.toJson(),
                ],
              },
          ],
        }),
      );
      if (hasRegression) exitCode = 1;
      return;
    }

    final detail = arguments.contains('--detail');
    stdout
      ..writeln('Log hygiene report')
      ..writeln('------------------');
    for (final metric in logHygieneMetricNames) {
      final count = report.countFor(metric);
      final baseline = baselines.valueFor(metric);
      final status = count <= baseline ? 'OK' : 'FAIL';
      stdout.writeln('$status  $metric: $count / $baseline');
      if (detail) {
        for (final violation in report.violationsFor(metric)) {
          stdout.writeln('    ${violation.site}  ${violation.detail}');
        }
      }
    }
    if (hasRegression) exitCode = 1;
  } on Object catch (error, stackTrace) {
    stderr
      ..writeln('Log-hygiene analysis failed: $error')
      ..writeln(stackTrace);
    exitCode = 1;
  }
}
