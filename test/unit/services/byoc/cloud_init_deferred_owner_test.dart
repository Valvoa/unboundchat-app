// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// cloud-init runs write_files before users_groups. A file owned by the
/// `unbound` user written in that early stage fails the whole module, so no
/// bootstrap script is written and setup never starts.
/// Every such file must be deferred to the final stage, which runs after the
/// user exists and before runcmd.
void main() {
  test('every write_files entry owned by unbound is deferred', () {
    final yaml = File(
      'test/fixtures/byoc_boot_cloud_init.yaml',
    ).readAsStringSync();
    final entries = yaml.split(RegExp(r'\n  - path: '));
    final owned = entries.where((e) => e.contains('owner: unbound')).toList();
    expect(owned, isNotEmpty);
    for (final entry in owned) {
      expect(
        entry,
        contains('defer: true'),
        reason: 'not deferred: ${entry.split('\n').first}',
      );
    }
  });
}
