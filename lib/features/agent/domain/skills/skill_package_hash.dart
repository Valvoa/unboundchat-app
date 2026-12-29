// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'skill_md_codec.dart';

/// Canonical content fingerprint shared by package edits and sync renames.
/// Device-local counters and timestamps never contribute to this value.
String skillPackageContentHash({
  required Map<String, Object?> frontmatter,
  required String body,
  required Map<String, String> files,
}) {
  final paths = files.keys.toList()..sort();
  return sha256
      .convert(
        utf8.encode(
          jsonEncode({
            'skill': const SkillMdCodec().serialize(
              SkillMdDocument(frontmatter, body),
            ),
            'files': {for (final path in paths) path: files[path]},
          }),
        ),
      )
      .toString();
}
