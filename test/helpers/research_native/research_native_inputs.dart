// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

/// Reuse an already installed, locked fixture input without installing packages.
String researchPlaywrightDirectory(String repository) {
  final directory =
      Platform.environment['UNBOUND_RESEARCH_TEST_PLAYWRIGHT'] ??
      '$repository/linux/browser/node_modules/playwright-core';
  final locked =
      jsonDecode(
            File(
              '$repository/linux/browser/package-lock.json',
            ).readAsStringSync(),
          )
          as Map;
  final installed =
      jsonDecode(File('$directory/package.json').readAsStringSync()) as Map;
  if (installed['version'] !=
      (locked['packages'] as Map)['node_modules/playwright-core']['version']) {
    throw StateError('Native fixture playwright version differs from lockfile');
  }
  return directory;
}
