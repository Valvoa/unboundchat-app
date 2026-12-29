// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

/// Resolves only preceding, hash-bound workspace seeds; never reads host files.
Map<String, List<int>> resolveEvaluationSeedBytes(List<Map> seeds) {
  if (seeds.length > 128) {
    throw const FormatException('evaluation_seed_list_bound');
  }
  final resolved = <String, List<int>>{};
  for (final seed in seeds) {
    final path = seed['path'];
    if (path is! String ||
        !path.startsWith('/chat/') ||
        WorkspacePath.tryParse(path)?.display != path ||
        resolved.containsKey(path)) {
      throw const FormatException('evaluation_seed_path');
    }
    List<int> bytes;
    if (seed.containsKey('content_seed_path')) {
      final reference = seed['content_seed_path'];
      final hash = seed['sha256'];
      if (seed.containsKey('content') ||
          seed.containsKey('content_base64') ||
          reference is! String ||
          !resolved.containsKey(reference) ||
          hash is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash) ||
          sha256.convert(resolved[reference]!).toString() != hash) {
        throw const FormatException('evaluation_seed_alias');
      }
      bytes = resolved[reference]!;
    } else {
      final text = seed['content'];
      final encoded = seed['content_base64'];
      if ((text is! String) == (encoded is! String)) {
        throw const FormatException('evaluation_seed_body');
      }
      bytes = text is String
          ? utf8.encode(text)
          : base64Decode(encoded as String);
    }
    if (bytes.length > 8 * 1024 * 1024) {
      throw const FormatException('evaluation_seed_bound');
    }
    resolved[path] = List<int>.unmodifiable(bytes);
  }
  return Map.unmodifiable(resolved);
}
