// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_limits.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

import 'large_table_fixture.dart';

/// Compile to a native executable to measure release-style parsing without UI.
void main() {
  final source = fullUnicodeTableSource();
  final largest = source.padRight(
    source.length + UiBlockLimits.maxSourceBytes - utf8.encode(source).length,
  );
  for (var i = 0; i < 100; i++) {
    parseUiBlock(largest);
  }
  final times = <int>[];
  final watch = Stopwatch();
  for (var i = 0; i < 500; i++) {
    watch
      ..reset()
      ..start();
    final block = parseUiBlock(largest);
    watch.stop();
    if (block is! UiTableBlock || block.rows.length != 100) {
      throw StateError('Largest allowed table did not parse');
    }
    times.add(watch.elapsedMicroseconds);
  }
  times.sort();
  stdout.writeln(
    'AOT parse: ${utf8.encode(largest).length} bytes, 100x8 cells, '
    '120 Unicode characters/cell; '
    'p50=${times[249]}us, p95=${times[474]}us, max=${times.last}us',
  );
}
