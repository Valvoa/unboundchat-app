// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/desktop_stream/rfb_input_gate.dart';
import 'package:unboundchat/services/e2e/desktop_stream/rfb_output_gate.dart';

void main() {
  DesktopInputGate input(int? Function() permit) {
    final gate = DesktopInputGate(permit);
    final handshake = gate.feed([
      82,
      70,
      66,
      32,
      48,
      48,
      51,
      46,
      48,
      48,
      56,
      10,
      1,
      0,
    ]);
    expect(handshake.last, 1);
    return gate;
  }

  const key = [4, 1, 0, 0, 0, 0, 0, 65], pointer = [5, 1, 0, 1, 0, 1];
  const clipboard = [6, 0, 0, 0, 0, 0, 0, 3, 65, 66, 67];
  test('Watch blocks split/coalesced input; keeps update requests', () {
    final gate = input(() => null);
    expect(gate.feed(key.sublist(0, 3)), isEmpty);
    expect(gate.feed([...key.sublist(3), ...pointer, ...clipboard]), isEmpty);
    final update = [3, 1, 0, 0, 0, 0, 0, 10, 0, 10];
    expect(gate.feed(update), update);
  });
  test('control allows key/pointer; clipboard stays blocked', () {
    final gate = input(() => 7);
    expect(gate.feed([...key, ...pointer, ...clipboard]), [...key, ...pointer]);
  });
  test('a partial input never inherits a new grant or survives revocation', () {
    int? permit;
    final gate = input(() => permit);
    gate.feed(key.sublist(0, 3));
    permit = 1;
    expect(gate.feed(key.sublist(3)), isEmpty);
    expect(gate.feed(key), key);
    gate.feed(pointer.sublist(0, 2));
    permit = null;
    expect(gate.feed(pointer.sublist(2)), isEmpty);
  });
  test(
    'encoding gate strips clipboard and compression; unknown types close',
    () {
      final gate = input(() => 1);
      final enc = ByteData(16)
        ..setUint8(0, 2)
        ..setUint16(2, 3)
        ..setInt32(4, 0)
        ..setInt32(8, -308)
        ..setInt32(12, 7);
      expect(gate.feed(enc.buffer.asUint8List()), [2, 0, 0, 1, 0, 0, 0, 0]);
      expect(() => gate.feed([99]), throwsFormatException);
      expect(() => gate.feed(List.filled(65537, 0)), throwsFormatException);
    },
  );
  DesktopOutputGate output() {
    final gate = DesktopOutputGate();
    gate.feed([82, 70, 66, 32, 48, 48, 51, 46, 48, 48, 56, 10]);
    gate.feed([1, 1]);
    gate.feed([0, 0, 0, 0]);
    final init = ByteData(24)
      ..setUint16(0, 4)
      ..setUint16(2, 4)
      ..setUint8(4, 32);
    gate.feed(init.buffer.asUint8List());
    return gate;
  }

  test('server clipboard removed even when split; later framebuffer kept', () {
    final gate = output();
    expect(gate.feed([3, 0, 0]), isEmpty);
    expect(gate.feed([0, 0, 0, 0, 3, 65]), isEmpty);
    expect(gate.feed([66, 67, 2]), [2]);
    expect(gate.feed([3, 0, 0, 0, 255, 255, 255, 253, 65, 66, 67, 2]), [2]);
  });
  test('server unknown encoding, oversized desktop and chunk fail closed', () {
    final gate = output();
    final rect = ByteData(16)
      ..setUint16(2, 1)
      ..setUint16(8, 1)
      ..setUint16(10, 1)
      ..setInt32(12, 7);
    expect(() => gate.feed(rect.buffer.asUint8List()), throwsFormatException);
    expect(() => output().feed(List.filled(65537, 0)), throwsFormatException);
    expect(() => output().feed([99]), throwsFormatException);
  });
}
