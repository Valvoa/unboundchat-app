// SPDX-License-Identifier: MIT
import 'package:test/test.dart';

import '../../../tool/install_hooks.dart';

void main() {
  group('validateHooksPath', () {
    test('accepts the one supported relative hooks directory', () {
      expect(
        validateHooksPath(expectedHooksPath, directoryExists: true),
        isNull,
      );
    });

    test('rejects unset and missing hook directories', () {
      expect(
        validateHooksPath(null, directoryExists: false),
        contains('unset'),
      );
      expect(
        validateHooksPath(expectedHooksPath, directoryExists: false),
        contains('missing directory'),
      );
    });

    test('rejects Unix, UNC, and Windows absolute paths', () {
      for (final path in <String>[
        '/tmp/hooks',
        r'\\server\share\hooks',
        r'C:\repo\scripts\hooks',
      ]) {
        expect(
          validateHooksPath(path, directoryExists: true),
          contains('must be relative'),
          reason: path,
        );
      }
    });

    test('rejects every other relative directory', () {
      expect(
        validateHooksPath('.git/hooks', directoryExists: true),
        contains('must be "scripts/hooks"'),
      );
    });
  });
}
