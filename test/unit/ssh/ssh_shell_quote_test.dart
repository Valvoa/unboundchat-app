// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/ssh/data/ssh_control_service.dart';

void main() {
  test(
    'shell quoting preserves hostile and Unicode input as one argument',
    () async {
      for (final value in [
        '',
        'space here',
        "it's quoted",
        r'$(printf injected)',
        '`printf injected`',
        'line one\nline two',
        'żółw 🐢',
      ]) {
        final result = await Process.run('sh', [
          '-c',
          'printf %s ${sshShellQuote(value)}',
        ]);
        expect(result.exitCode, 0);
        expect(utf8.encode(result.stdout as String), utf8.encode(value));
      }
    },
  );
}
