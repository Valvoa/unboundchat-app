// SPDX-License-Identifier: MIT
import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import 'evaluation_seed_aliases.dart';

/// Immutable source bytes shared with an independently declared workspace seed.
class EvaluationSeedSource {
  EvaluationSeedSource(List<int> bytes, this.mimeType)
    : bytes = List<int>.unmodifiable(bytes);
  final List<int> bytes;
  final String mimeType;
}

Map<String, EvaluationSeedSource> validateEvaluationSeedSources(
  Map<String, Object?> task,
) {
  final result = <String, EvaluationSeedSource>{};
  final seeds = (task['seed_files'] as List? ?? const [])
      .whereType<Map>()
      .toList();
  final resolved = resolveEvaluationSeedBytes(seeds);
  for (final route
      in (task['source_routes'] as List? ?? const []).whereType<Map>()) {
    if (!route.containsKey('seed_path')) continue;
    final raw = route['seed_path'];
    if (raw is! String ||
        WorkspacePath.tryParse(raw)?.display != raw ||
        route.containsKey('body') ||
        route.containsKey('body_base64') ||
        route.containsKey('content_base64')) {
      throw const FormatException('evaluation_source_seed_reference');
    }
    final referencePath = WorkspacePath.tryParse(raw)!;
    final matches = seeds
        .where(
          (seed) =>
              seed['path'] is String &&
              WorkspacePath.tryParse(seed['path'] as String) == referencePath,
        )
        .toList();
    if (matches.length != 1) {
      throw const FormatException(
        'evaluation_source_seed_missing_or_ambiguous',
      );
    }
    final seed = matches.single;
    final bytes = resolved[raw];
    if (bytes == null) {
      throw const FormatException(
        'evaluation_source_seed_missing_or_ambiguous',
      );
    }
    final hash = route['sha256'];
    if (bytes.length > 8 * 1024 * 1024 ||
        hash is! String ||
        sha256.convert(bytes).toString() != hash) {
      throw const FormatException('evaluation_source_seed_hash_or_bound');
    }
    for (final key in ['source_receipts', 'source_capture_receipts']) {
      for (final receipt in (task[key] as List? ?? const []).whereType<Map>()) {
        if ((receipt['url'] ?? receipt['source_url']) == route['url'] &&
            receipt['sha256'] != hash) {
          throw const FormatException('evaluation_source_seed_capture_hash');
        }
      }
    }
    final mime = seed['mime_type'] ?? 'text/plain';
    if (mime is! String || mime.isEmpty) {
      throw const FormatException('evaluation_source_seed_mime');
    }
    final headers = route['headers'];
    if (headers != null && headers is! Map) {
      throw const FormatException('evaluation_source_headers');
    }
    final types = (headers as Map? ?? const {}).entries
        .where((e) => e.key.toString().toLowerCase() == 'content-type')
        .toList();
    if (types.length > 1 ||
        types.isNotEmpty &&
            types.single.value
                    .toString()
                    .split(';')
                    .first
                    .trim()
                    .toLowerCase() !=
                mime.split(';').first.trim().toLowerCase()) {
      throw const FormatException('evaluation_source_seed_mime_mismatch');
    }
    result[raw] = EvaluationSeedSource(bytes, mime);
  }
  return Map.unmodifiable(result);
}
