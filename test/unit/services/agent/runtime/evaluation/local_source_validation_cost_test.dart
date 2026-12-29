// SPDX-License-Identifier: MIT
// Admission cost must not grow with rows x seed bytes; native tests pay it twice.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../../../helpers/research_evaluation/evaluation_local_sources.dart';
import '../../../../../helpers/research_evaluation/evaluation_seed_aliases.dart';

const _path = '/chat/sources/view.txt';

Map<String, Object?> _task({int rows = 40, String? secondSha}) {
  final text = List.generate(400, (i) => 'line $i').join('\n');
  final sha = sha256.convert(utf8.encode(text)).toString();
  return {
    'seed_files': [
      {'path': '/chat/sources/raw.txt', 'content': text},
      {
        'path': _path,
        'content_seed_path': '/chat/sources/raw.txt',
        'sha256': sha,
        'mime_type': 'text/plain',
      },
    ],
    'qualification': {'local_source_contract': nativeSourceProcessingContract},
    'oracles': {
      'required_local_sources': [
        for (var i = 0; i < rows; i++)
          {
            'path': _path,
            'sha256': i == 1 && secondSha != null ? secondSha : sha,
            'required_tool': 'execute_code',
            'encoding': 'text',
            'offset': 1 + i * 10,
            'limit': 10,
          },
      ],
    },
  };
}

void main() {
  test('local source admission resolves the seed list once for all rows', () {
    var resolutions = 0;
    validateLocalSourceOracles(
      _task(),
      resolveSeeds: (seeds) {
        resolutions++;
        return resolveEvaluationSeedBytes(seeds);
      },
    );
    expect(resolutions, 1);
  });

  test('memoized admission keeps every per-row rejection', () {
    var resolutions = 0;
    Map<String, List<int>> counted(List<Map> seeds) {
      resolutions++;
      return resolveEvaluationSeedBytes(seeds);
    }

    final empty = _task(rows: 0);
    validateLocalSourceOracles(empty, resolveSeeds: counted);
    expect(resolutions, 0, reason: 'no row, no seed decoding');

    expect(
      () => validateLocalSourceOracles(_task(secondSha: 'f' * 64)),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          'evaluation_local_source_seed_hash',
        ),
      ),
    );
    expect(
      () => validateLocalSourceOracles(_task(rows: 41)),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          'evaluation_native_text_processing_missing_lines',
        ),
      ),
    );
    final broken = _task(rows: 2);
    ((broken['seed_files'] as List)[1] as Map)['sha256'] = 'e' * 64;
    expect(
      () => validateLocalSourceOracles(broken),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          'evaluation_seed_alias',
        ),
      ),
    );
  });
}
