// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/generate_log_events_facade.dart' as generator;
import '../../helpers/public_copy.dart';

/// The registry facade is exempt from the large-file ceiling because it is a
/// pure mechanical index (2026-07-31 measurement-policy correction,
/// chatapp-pyrp.7). This test is the compensating control: every substantive
/// line must be an alias, an import/export, the values aggregate, or
/// documentation — so the exemption can never shelter real logic.
void main() {
  test('the LogEvents facade matches the generated registry', () {
    final facade = withoutLicenceLine(
      File(generator.facadePath).readAsStringSync(),
    );
    expect(
      generator.facadeIsCurrent(facade),
      isTrue,
      reason: 'Run dart run tool/generate_log_events_facade.dart.',
    );
    expect(
      generator.facadeIsCurrent(
        facade.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n'),
      ),
      isTrue,
      reason: 'CRLF line endings from a Windows checkout are not drift.',
    );
    expect(generator.facadeIsCurrent('$facade// drift\n'), isFalse);
  });

  test(
    'the LogEvents facade contains only alias lines and the values list',
    () {
      final lines = File(
        'lib/services/logging/log_events.dart',
      ).readAsLinesSync();

      final allowed = <RegExp>[
        RegExp(r'^\s*$'),
        RegExp(r'^\s*//'),
        RegExp(r'^\s*///'),
        RegExp(r"^import '[^']+';$"),
        RegExp(r"^import '[^']+' as \w+;$"),
        RegExp(r"^export '[^']+';$"),
        RegExp(r'^abstract final class LogEvents \{$'),
        RegExp(r'^\}$'),
        RegExp(r'^\s*static const \w+ =$'),
        RegExp(r'^\s*static const \w+ = \w+\.\w+;$'),
        RegExp(r'^\s*\w+\.\w+;$'),
        RegExp(r'^\s*static const values = <LogEvent>\[$'),
        RegExp(r'^\s*\.\.\.\w+\.\w+,$'),
        RegExp(r'^\s*\];$'),
      ];

      final violations = <String>[];
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (!allowed.any((p) => p.hasMatch(line))) {
          violations.add('${i + 1}: $line');
        }
      }

      expect(
        violations,
        isEmpty,
        reason:
            'log_events.dart is exempt from the large-file ceiling ONLY as a '
            'pure alias index. These lines are not alias/import/values lines — '
            'move real logic elsewhere or revisit the exemption:\n'
            '${violations.join('\n')}',
      );
    },
  );
}
