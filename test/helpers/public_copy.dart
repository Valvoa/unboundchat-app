// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:test/test.dart' show markTestSkipped;

/// Whether the tests run in the public source copy. Every branch on this is dead
/// in the private checkout: no test is skipped or changed there.
final isPublicCopy = isPublicCopyAt('.');

/// Whether [root] is a public source copy: it has the manifest of the export tool
/// and lacks the closed staging profile. A stray manifest alone does not turn the
/// private checkout into a copy. `config/production.json` is no sign, because the
/// README tells self-hosters to write their own.
bool isPublicCopyAt(String root) =>
    File('$root/EXPORT_MANIFEST.json').existsSync() &&
    !File('$root/config/staging.json').existsSync();

/// Marks the running test as skipped in the public copy, because it is about
/// [input], which the copy does not have.
bool skipInPublicCopy(String input) {
  if (isPublicCopy) markTestSkipped('$input is not in the public copy');
  return isPublicCopy;
}

/// Whether the tests run in the public copy on a machine that is not prepared
/// to open a real page in Chromium.
final isPublicCopyWithoutChromium =
    isPublicCopy &&
    ![
      Platform.environment['UNBOUND_TEST_CHROMIUM'] ?? '/snap/bin/chromium',
      'linux/browser/node_modules/playwright-core/index.mjs',
    ].every((path) => File(path).existsSync());

/// Marks the running test as skipped where [isPublicCopyWithoutChromium].
bool skipWithoutChromiumInPublicCopy() {
  if (isPublicCopyWithoutChromium) {
    markTestSkipped(
      'needs `npm ci` in linux/browser and UNBOUND_TEST_CHROMIUM=<path>',
    );
  }
  return isPublicCopyWithoutChromium;
}

/// Marks the running test as skipped in the public copy when one of the
/// environment [variables] it needs is not set.
bool skipInPublicCopyWithout(List<String> variables) {
  final skip =
      isPublicCopy &&
      variables.any((name) => Platform.environment[name] == null);
  if (skip) markTestSkipped('needs ${variables.join(', ')}');
  return skip;
}

/// [text] without the licence line the export tool puts above each source file of
/// the public copy. In the private checkout such a line is a difference.
String withoutLicenceLine(String text) =>
    isPublicCopy ? text.replaceFirst(_licenceLine, '') : text;

final _licenceLine = RegExp(
  r'^(?://|--|#|<!--|/\*) SPDX-License-Identifier: \S+(?: (?:-->|\*/))?\r?\n',
);
