// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'skill_model.dart';
import 'skill_package_hash.dart';

/// Positive retained evidence for an adopted stock recipe. A matching name
/// alone or adoption without its bundled baseline cannot merge identities.
class SkillStockLineage {
  const SkillStockLineage(this.key, this.baselineVersion, this.baselineHash);
  final String key;
  final int baselineVersion;
  final String baselineHash;
}

typedef SkillLineageVersion = ({int number, String reason, String snapshot});

SkillStockLineage? adoptedStockLineage(
  String name,
  Iterable<SkillLineageVersion> versions,
) {
  SkillStockLineage? baseline;
  for (final version in versions) {
    if (!{
      'import',
      'bundled_update',
      'migration',
      'adopt',
    }.contains(version.reason)) {
      continue;
    }
    if (version.snapshot.length > 32 * 1024 * 1024) {
      throw const FormatException('Skill lineage snapshot exceeds its bound');
    }
    final decoded = jsonDecode(version.snapshot);
    if (decoded is! Map<String, dynamic> ||
        decoded['name'] != name ||
        decoded['skillMd'] is! String ||
        decoded['files'] is! Map<String, dynamic>) {
      throw const FormatException('Invalid skill lineage snapshot');
    }
    final snapshot = decoded;
    final provenance = snapshot['provenance'];
    if (provenance != 'bundled' && version.reason != 'adopt') continue;
    final parsed = SkillPackage.fromSkillMd(snapshot['skillMd'] as String);
    if (parsed.name != name) {
      throw const FormatException('Skill lineage recipe does not match');
    }
    final files = <String, String>{};
    var byteCount = utf8.encode(snapshot['skillMd'] as String).length;
    for (final entry in (snapshot['files'] as Map<String, dynamic>).entries) {
      final content = entry.value;
      if (content is! String || validateSkillFilePath(entry.key) != null) {
        throw const FormatException('Invalid skill lineage support');
      }
      final bytes = utf8.encode(content).length;
      byteCount += bytes;
      if (bytes > 1024 * 1024 || byteCount > 5 * 1024 * 1024) {
        throw const FormatException('Skill lineage package exceeds its bound');
      }
      files[entry.key] = content;
    }
    final hash = skillPackageContentHash(
      frontmatter: parsed.frontmatter,
      body: parsed.body,
      files: files,
    );
    if (snapshot.containsKey('contentHash') &&
        snapshot['contentHash'] != hash) {
      throw const FormatException('Skill lineage package hash does not match');
    }
    if (version.reason == 'adopt') {
      if (provenance == 'user' && baseline != null) return baseline;
      continue;
    }
    if (snapshot.containsKey('bundledKey') && snapshot['bundledKey'] != name) {
      throw const FormatException('Skill lineage stock key does not match');
    }
    baseline = SkillStockLineage(name, version.number, hash);
  }
  return null;
}
