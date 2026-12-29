// SPDX-License-Identifier: MIT
/// Architecture ratchet for structured logging and silent failures.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/log_hygiene/rules.dart';

void main() {
  test('log hygiene metrics do not exceed their shared baselines', () {
    final libRoot = Directory('lib');
    expect(
      libRoot.existsSync(),
      isTrue,
      reason: 'expected lib to exist (run from repo root)',
    );

    final report = analyzeLogHygiene(libRoot: libRoot);
    final baselines = loadLogHygieneBaselines(
      File('tool/thresholds_baseline.json'),
      allowOtherMetrics: true,
    );

    for (final metric in logHygieneMetricNames) {
      final count = report.countFor(metric);
      final baseline = baselines.valueFor(metric);
      final sites = report.violationsFor(metric);
      expect(
        count,
        lessThanOrEqualTo(baseline),
        reason: _formatRegression(metric, count, baseline, sites),
      );
    }
  });

  test('R5 covers binder-less on clauses but not wildcard catches', () {
    final tempRoot = Directory.systemTemp.createTempSync('log_hygiene_test.');
    addTearDown(() => tempRoot.deleteSync(recursive: true));
    final libRoot = Directory('${tempRoot.path}/lib')..createSync();
    File('${libRoot.path}/sample.dart').writeAsStringSync(r'''
Object? parseValue(String input) {
  try {
    return int.parse(input);
  } on FormatException {
    return null;
  }
}

void ignoreFailure() {
  try {
    throw StateError('ignored');
  } catch (_) {}
}
''');

    final violations = analyzeLogHygiene(
      libRoot: libRoot,
    ).violationsFor(unhandledCatchCount);

    expect(violations, hasLength(1));
    expect(violations.single.site, 'lib/sample.dart:4');
    expect(
      violations.single.detail,
      'catch clause has no log, throw, user feedback, or hygiene exemption',
    );
  });
}

String _formatRegression(
  String metric,
  int count,
  int baseline,
  List<LogHygieneViolation> violations,
) {
  final buffer = StringBuffer()
    ..writeln(
      'LOG HYGIENE REGRESSION: $metric measured $count '
      '(baseline $baseline).',
    )
    ..writeln('Fix the new sites; ratcheted baselines may only decrease.')
    ..writeln();
  for (final violation in violations) {
    buffer.writeln('  ${violation.site}  ${violation.detail}');
  }
  return buffer.toString();
}
