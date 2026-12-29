// SPDX-License-Identifier: MIT
// Negative decoder controls: no namespace/source admission can be minted here.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../../../helpers/research_evaluation/evaluation_source_inspection.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final cases = <String, String?>{
    'absent': null,
    'malformed': '{',
    'truncated': '{"contract":',
    'oversized': 'x' * 16385,
    'false retirement': jsonEncode({'namespace_tree_retired': false}),
    'wrong actual PID type': jsonEncode({
      'contract': 'bounded_document_namespace_owner_v1',
      'namespace_tree_retired': true,
      'direct_child_reaped': true,
      'streams_settled': true,
      'owned_pid': true,
      'returncode': 0,
      'timed_out': false,
      'retirement_seconds': 5,
    }),
  };
  for (final entry in cases.entries) {
    test('${entry.key} retains same real process and stream futures', () async {
      final evidence = await Directory.systemTemp.createTemp(
        'retirement-refusal-',
      );
      final process = await Process.start(
        Platform.isWindows ? 'cmd.exe' : '/bin/sh',
        Platform.isWindows ? ['/d', '/c', 'exit 0'] : ['-c', 'exit 0'],
      );
      final stdout = process.stdout.drain<void>();
      final stderr = process.stderr.drain<void>();
      await process.exitCode;
      await Future.wait([stdout, stderr]);
      try {
        if (entry.value != null) {
          final directory = Directory('${evidence.path}/namespace-owner');
          await directory.create();
          await File(
            '${directory.path}/namespace-retired.json',
          ).writeAsString(entry.value!);
        }
        try {
          await readSourceInspectionNamespaceRetirement(
            evidence,
            process,
            stdout,
            stderr,
          );
          fail('Invalid acknowledgement must refuse');
        } on SourceInspectionNamespaceRetirementUncertain catch (error) {
          expect(identical(error.process, process), isTrue);
          expect(identical(error.stdoutSettled, stdout), isTrue);
          expect(identical(error.stderrSettled, stderr), isTrue);
          expect(error.evidence.path, evidence.path);
          expect(await evidence.exists(), isTrue);
          expect(error.primary, isNotNull);
        }
      } finally {
        // Controlled decoder fixture has no namespace descendants; the exact
        // direct child was actually joined above. External test teardown only.
        await evidence.delete(recursive: true);
      }
    });
  }
}
