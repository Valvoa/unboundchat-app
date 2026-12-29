// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'report.dart';

void main() {
  test('analyze UI block evaluation with the native parser', () async {
    final input = Platform.environment['UI_BLOCK_EVAL_INPUT'];
    final out = Platform.environment['UI_BLOCK_EVAL_OUT'];
    if (input == null || out == null) {
      throw StateError('Run this worker through tool/eval_ui_blocks.dart');
    }
    final records = (jsonDecode(await File(input).readAsString()) as List)
        .cast<Map<String, dynamic>>();
    final report = buildReport(records);
    await File(
      '$out/report.json',
    ).writeAsString('${const JsonEncoder.withIndent('  ').convert(report)}\n');
    await File('$out/report.md').writeAsString(markdownReport(report));
  });
}
