// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'cloud_init_systemd_test.dart' show renderBoot;

void main() {
  test(
    'rendered swap stage survives memory peaks and reports failures',
    () async {
      final dir = await Directory('build').createTemp('byoc-swap-test-');
      addTearDown(() => dir.delete(recursive: true));
      final yaml = File('${dir.path}/cloud-init.yaml');
      await yaml.writeAsString(renderBoot('marko-agent'));
      final result = await Process.run('/usr/bin/python3', [
        'test/unit/services/byoc/cloud_init_swap_probe.py',
        yaml.path,
        dir.absolute.path,
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('swap scenarios passed'));
    },
  );
}
