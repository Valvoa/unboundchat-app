// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:test/test.dart';

import '../../../helpers/public_copy.dart';

void main() {
  for (final file in <String>[
    'test_worker_scoring_regressions.py',
    'test_task_oracles.py',
    'test_owned_worker_shutdown_contract.py',
  ]) {
    test(
      'worker and scorer contracts: $file',
      () async {
        if (file == 'test_task_oracles.py' && skipInPublicCopy(file)) return;
        final result = await Process.run('python3', <String>[
          '-m',
          'unittest',
          'discover',
          '-s',
          'test/unit/tooling/research_evaluation',
          '-p',
          file,
          '-v',
        ]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      },
      skip: !Platform.isLinux
          ? 'Pipe selectors and contained directory snapshots require Linux.'
          : false,
      timeout: const Timeout(Duration(seconds: 15)),
    );
  }
}
