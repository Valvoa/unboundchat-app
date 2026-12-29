// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/debug_control/log_ring_buffer.dart';

void main() {
  test('a step includes its first and last new log entries', () {
    final ring = LogRingBuffer();
    ring.append('before');
    final start = ring.cursor;
    ring.append('first');
    ring.append('last');
    final end = ring.cursor;
    ring.append('after');
    expect(ring.slice(fromSeq: start, toSeq: end).lines, ['first', 'last']);
  });

  test('empty-buffer cursor includes the very first line', () {
    final ring = LogRingBuffer();
    final start = ring.cursor;
    ring.append('first');
    expect(ring.slice(fromSeq: start).lines, ['first']);
  });
}
