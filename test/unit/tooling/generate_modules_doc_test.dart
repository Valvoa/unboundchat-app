// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/generate_modules_doc.dart';
import '../architecture/layering_rules.dart';

void main() {
  test('module guidance reflects every shared rule in sorted order', () {
    final rendered = renderModulesDoc();
    expect(renderModulesDoc(), rendered);
    final targets = layeringAllowlist.keys.toList()..sort();
    var previous = -1;
    for (final target in targets) {
      final position = rendered.indexOf('| `$target` |');
      expect(position, greaterThan(previous));
      previous = position;
      expect(rendered, contains(layeringAllowlist[target]!));
    }
    for (final pin in existingExtendedLeaks) {
      final pair = pin.split(' -> ');
      expect(rendered, contains('| `${pair[0]}` | `${pair[1]}` |'));
    }
    expect(rendered, contains('**$maxPendingTriageCount**'));
    expect(File('docs/modules.md').readAsStringSync(), rendered);
  });

  test('check mode accepts the committed generated document', () async {
    final result = await Process.run('dart', [
      'run',
      'tool/generate_modules_doc.dart',
      '--check',
    ]);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  });
}
