// SPDX-License-Identifier: MIT
import 'dart:collection';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/sandbox_reply_framer.dart';

void main() {
  test('large fragmented native RPC has linear input access', () {
    final bytes = utf8.encode(
      '${jsonEncode({
        'type': 'tool_rpc',
        'id': 1,
        'tool': 'write_file',
        'args': {'content': '漢🙂' * 1100000},
      })}\n',
    );
    final framer = SandboxReplyFramer();
    final chunks = <_CountedBytes>[];
    List<int>? line;
    for (var i = 0; i < bytes.length; i += 1024) {
      final chunk = _CountedBytes(
        bytes.sublist(i, (i + 1024).clamp(0, bytes.length)),
      );
      chunks.add(chunk);
      framer.add(chunk);
      line = framer.takeLine();
      if (i + 1024 < bytes.length) expect(line, isNull);
    }
    expect(line, bytes.sublist(0, bytes.length - 1));
    expect(
      chunks.fold<int>(0, (sum, chunk) => sum + chunk.reads),
      lessThanOrEqualTo(bytes.length * 2),
    );
    expect(framer.takeLine(), isNull);
  });

  test('partial and coalesced lines retain precise framing', () {
    final framer = SandboxReplyFramer();
    framer.add([1, 2]);
    expect(framer.takeLine(), isNull);
    framer.add([3, 10, 4, 10, 10, 5]);
    expect(framer.takeLine(), [1, 2, 3]);
    expect(framer.takeLine(), [4]);
    expect(framer.takeLine(), isEmpty);
    expect(framer.takeLine(), isNull);
    framer.add([6, 10]);
    expect(framer.takeLine(), [5, 6]);
  });

  test('guardian explicitly retains its 20 MiB envelope bound', () {
    final framer = SandboxReplyFramer(maxBufferedBytes: 20 * 1024 * 1024);
    framer.add(List.filled(20 * 1024 * 1024, 1));
    expect(framer.takeLine(), isNull);
    expect(() => framer.add([10]), throwsFormatException);
  });

  test('aggregate cap is checked before dispatching a coalesced batch', () {
    final framer = SandboxReplyFramer(maxBufferedBytes: 4);
    framer.add([1, 2]);
    expect(() => framer.add([10, 3, 10]), throwsFormatException);
    expect(framer.takeLine(), isNull);
  });

  test('existing unread byte bound is unchanged', () {
    final framer = SandboxReplyFramer();
    framer.add(List.filled(16 * 1024 * 1024, 1));
    expect(framer.takeLine(), isNull);
    expect(() => framer.add([1]), throwsFormatException);
    final lines = SandboxReplyFramer();
    lines.add([10]);
    expect(lines.takeLine(), isEmpty);
    lines.add(List.filled(16 * 1024 * 1024, 1));
  });
}

class _CountedBytes extends ListBase<int> {
  _CountedBytes(this.bytes);
  final List<int> bytes;
  int reads = 0;
  @override
  int get length => bytes.length;
  @override
  set length(int value) => throw UnsupportedError('immutable fixture');
  @override
  int operator [](int index) {
    reads++;
    return bytes[index];
  }

  @override
  void operator []=(int index, int value) =>
      throw UnsupportedError('immutable fixture');
}
