// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../../../../helpers/research_evaluation/evaluation_seed_aliases.dart';
import '../../../../../helpers/research_evaluation/evaluation_seed_sources.dart';

void main() {
  final hash = sha256.convert(utf8.encode('full source')).toString();
  Map<String, Object?> original() => {
    'path': '/chat/a/raw',
    'content': 'full source',
  };
  Map<String, Object?> alias() => {
    'path': '/chat/a/bundled',
    'content_seed_path': '/chat/a/raw',
    'sha256': hash,
  };
  test('noncanonical route reference fails typed before seed lookup', () {
    expect(
      () => validateEvaluationSeedSources({
        'seed_files': [original()],
        'source_routes': [
          {
            'url': 'https://example.com/source',
            'seed_path': '/chat//a/raw',
            'sha256': hash,
          },
        ],
      }),
      throwsFormatException,
    );
  });
  test('same exact bytes preserve distinct logical paths', () {
    final rows = resolveEvaluationSeedBytes([original(), alias()]);
    expect(rows.keys, ['/chat/a/raw', '/chat/a/bundled']);
    expect(rows.values.first, rows.values.last);
    expect(() => rows.values.last.add(0), throwsUnsupportedError);
  });
  for (final kind in [
    'forward',
    'cycle',
    'undefined',
    'host',
    'mixed',
    'wrong_hash',
    'duplicate',
  ]) {
    test('reject $kind alias without reading a host path', () {
      final row = alias();
      var rows = <Map>[original(), row];
      switch (kind) {
        case 'forward':
          rows = [row, original()];
        case 'cycle':
          row['content_seed_path'] = row['path'];
        case 'undefined':
          row['content_seed_path'] = '/chat/a/missing';
        case 'host':
          row['content_seed_path'] = '/etc/passwd';
        case 'mixed':
          row['content'] = 'full source';
        case 'wrong_hash':
          row['sha256'] = '0' * 64;
        case 'duplicate':
          row['path'] = '/chat/a/raw';
      }
      expect(() => resolveEvaluationSeedBytes(rows), throwsFormatException);
    });
  }
}
