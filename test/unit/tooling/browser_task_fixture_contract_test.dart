// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../helpers/browser_task_fixtures.dart';
import '../../helpers/public_copy.dart';

const _taskNames = [
  'wiki-search',
  'autocomplete',
  'cookie-overlay',
  'date-picker',
  'form-controls',
  'controlled-inputs',
  'shadow-slots',
  'same-origin-frame',
  'cross-origin-frame',
  'inner-scroll',
  'infinite-scroll',
  'pagination',
  'large-content',
  'dialogs',
  'upload',
  'new-tab',
  'redirect-chain',
  'uncertain-submit',
  'tamper',
];

void main() {
  test('Android fixture bundle matches every canonical HTML byte', () {
    expect(browserTaskFixtures.keys, unorderedEquals(_taskNames));
    for (final entry in browserTaskFixtures.entries) {
      expect(
        entry.value,
        withoutLicenceLine(
          File(
            'test/fixtures/browser/tasks/${entry.key}.html',
          ).readAsStringSync(),
        ),
        reason: entry.key,
      );
    }
  });

  test('all shared task fixtures have state and no remote dependencies', () {
    for (final name in _taskNames) {
      final file = File('test/fixtures/browser/tasks/$name.html');
      expect(file.existsSync(), isTrue, reason: '$name must be kept');
      final html = file.readAsStringSync();
      expect(html, contains('<!doctype html>'));
      expect(html, contains('id="task-state"'), reason: name);
      expect(html, isNot(matches(RegExp(r'(?:src|href)="https?://'))));
      expect(html, isNot(contains('cdn.')));
    }
  });
}
