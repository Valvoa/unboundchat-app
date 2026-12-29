// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/services.dart';

import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/domain/skills/skill_model.dart';

/// Reads the checked-in skill manifest through Flutter's asset bundle.
class BundledSkillLoader {
  const BundledSkillLoader(this.assets);

  final AssetBundle assets;

  /// Loads every package before changing the database, then syncs the set.
  Future<void> sync(DriftSkillRepository repository) async {
    final manifest =
        jsonDecode(await assets.loadString('assets/agent_skills/manifest.json'))
            as Map<String, dynamic>;
    final listed = manifest['skills'];
    if (listed is! List) throw const FormatException('Invalid skill manifest.');
    final packages = <String, SkillPackage>{};
    for (final item in listed) {
      if (item is! Map) throw const FormatException('Invalid skill entry.');
      final record = item.cast<String, dynamic>();
      final name = record['name'];
      final directory = record['path'];
      final listedFiles = record['files'];
      if (name is! String ||
          !isValidSkillName(name) ||
          directory is! String ||
          directory.startsWith('/') ||
          directory.split('/').any((part) => part == '.' || part == '..') ||
          listedFiles is! List ||
          !listedFiles.contains('SKILL.md')) {
        throw const FormatException('Invalid skill manifest entry.');
      }
      final files = <String, SkillFile>{};
      for (final file in listedFiles) {
        if (file is! String ||
            (file != 'SKILL.md' && validateSkillFilePath(file) != null)) {
          throw const FormatException('Invalid skill manifest file.');
        }
        if (file == 'SKILL.md') continue;
        files[file] = SkillFile(
          content: await assets.loadString(
            'assets/agent_skills/$directory/$file',
          ),
          kind: kindForPath(file),
        );
      }
      final source = await assets.loadString(
        'assets/agent_skills/$directory/SKILL.md',
      );
      final parsed = SkillPackage.fromSkillMd(
        source,
        category: record['category'] as String?,
        provenance: SkillProvenance.bundled,
      );
      if (parsed.name != name || packages.containsKey(name)) {
        throw const FormatException('Duplicate or mismatched bundled skill.');
      }
      packages[name] = parsed.copyWith(files: files);
    }
    await repository.syncBundled(packages);
  }
}
