// SPDX-License-Identifier: MIT
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test('every migration step file exists', () {
    for (var v = 2; v <= 72; v++) {
      expect(
        File(
          'lib/core/database/migrations/migration_v${v.toString().padLeft(2, '0')}.dart',
        ).existsSync(),
        isTrue,
        reason: 'migration step file for v$v must exist',
      );
    }
  });
}
