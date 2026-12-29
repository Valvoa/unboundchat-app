// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('P121 legacy surface APIs and filenames stay deleted', () {
    const deletedPaths = [
      'lib/shared/widgets/gradient_scaffold.dart',
      'lib/shared/utils/glass_overlays.dart',
    ];
    for (final path in deletedPaths) {
      expect(File(path).existsSync(), isFalse, reason: '$path was restored');
    }

    const bannedIdentifiers = [
      'GradientScaffold',
      'showGlassDialog',
      'showGlassBottomSheet',
      'showGlassMenu',
      'gradient_scaffold.dart',
      'glass_overlays.dart',
    ];
    final violations = <String>[];
    final dartFiles = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'));
    for (final file in dartFiles) {
      final source = file.readAsStringSync();
      for (final identifier in bannedIdentifiers) {
        if (source.contains(identifier)) {
          violations.add('${file.path}: $identifier');
        }
      }
    }
    expect(violations, isEmpty, reason: violations.join('\n'));
  });

  test('P121 surface primitives remain opaque and blur-free', () {
    final surfaceSources = [
      File('lib/shared/widgets/app_canvas.dart').readAsStringSync(),
      File('lib/shared/widgets/app_surface.dart').readAsStringSync(),
      File('lib/shared/utils/app_overlays.dart').readAsStringSync(),
    ].join('\n');

    expect(surfaceSources, isNot(contains('BackdropFilter')));
    expect(surfaceSources, isNot(contains('ImageFilter.blur')));
  });
}
