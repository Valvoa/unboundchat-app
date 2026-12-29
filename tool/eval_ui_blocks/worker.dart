// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

/// Callout parsing currently reaches Flutter through markdown_plain_text.dart.
/// Keep that exact parser in a Flutter process, with no lib changes or copies.
Future<void> analyzeWithFlutter(
  List<Map<String, dynamic>> records,
  Directory out,
) async {
  final temp = await out.createTemp('.ui-block-analysis-');
  try {
    final input = File('${temp.path}/input.json');
    await input.writeAsString(jsonEncode(records));
    if (Platform.isLinux) {
      final guard = await Process.run('bash', [
        '-c',
        'while pgrep -f "quality_gate[.]dart (nightly|premerge|release)|tool/release[.]dart" >/dev/null; do sleep 60; done',
      ]);
      if (guard.exitCode != 0) throw StateError('Machine guard could not run');
    }
    final child = await Process.run(
      'flutter',
      [
        'test',
        '--no-pub',
        '--concurrency=1',
        'tool/eval_ui_blocks/parser_worker.dart',
      ],
      environment: {
        for (final entry in Platform.environment.entries)
          if (entry.key != 'OPENROUTER_API_KEY') entry.key: entry.value,
        'UI_BLOCK_EVAL_INPUT': input.absolute.path,
        'UI_BLOCK_EVAL_OUT': out.absolute.path,
      },
      includeParentEnvironment: false,
    );
    if (child.exitCode != 0) {
      await File(
        '${out.path}/analysis-worker.log',
      ).writeAsString('${child.stdout}\n${child.stderr}');
      throw StateError('Native parser worker failed; see analysis-worker.log');
    }
  } finally {
    await temp.delete(recursive: true);
  }
}
