// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// PostgreSQL rejects a regex bound above 255 with 2201B at run time, so a
/// check like `!~ '^x{1,1024}$'` refuses every row it is meant to admit. The
/// trail field did not reach app_logs before 20261025120000 for exactly this
/// reason.
void main() {
  // Superseded definitions; 20261025120000 replaced the last of them.
  const historical = {
    '20260802140000_telemetry_trail_field.sql',
    '20260908094200_shared_telemetry_admission.sql',
    '20261019120000_agent_tool_fault_daily.sql',
  };

  test('no migration puts a regex bound above 255 in a string literal', () {
    final offenders = <String>[];
    final files =
        Directory('supabase/migrations')
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.sql'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    expect(files, isNotEmpty);
    for (final file in files) {
      final name = file.uri.pathSegments.last;
      final lines = file.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final code = lines[i].split('--').first;
        for (final literal in RegExp(r"'[^']*'").allMatches(code)) {
          for (final bound in RegExp(
            r'\{(\d+)(?:,(\d+))?\}',
          ).allMatches(literal.group(0)!)) {
            final high = int.parse(bound.group(2) ?? bound.group(1)!);
            if (high > 255) offenders.add('$name:${i + 1} ${bound.group(0)}');
          }
        }
      }
    }
    expect(
      offenders.map((o) => o.split(':').first).toSet(),
      historical,
      reason: 'New regex bounds above 255: $offenders',
    );
  });
}
