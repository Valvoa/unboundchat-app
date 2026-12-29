// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

/// Unicode code points mapped by a TrueType font's cmap (formats 4 and 12).
Set<int> _mappedCodePoints(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final tableCount = data.getUint16(4);
  int? cmapOffset;
  for (var i = 0; i < tableCount; i++) {
    final record = 12 + i * 16;
    final tag = String.fromCharCodes(bytes.sublist(record, record + 4));
    if (tag == 'cmap') cmapOffset = data.getUint32(record + 8);
  }
  if (cmapOffset == null) throw StateError('font has no cmap table');
  final mapped = <int>{};
  final subtables = data.getUint16(cmapOffset + 2);
  for (var i = 0; i < subtables; i++) {
    final offset = cmapOffset + data.getUint32(cmapOffset + 8 + i * 8);
    final format = data.getUint16(offset);
    if (format == 4) {
      final segments = data.getUint16(offset + 6) ~/ 2;
      final ends = offset + 14;
      final starts = ends + segments * 2 + 2;
      final deltas = starts + segments * 2;
      final ranges = deltas + segments * 2;
      for (var s = 0; s < segments; s++) {
        final end = data.getUint16(ends + s * 2);
        final start = data.getUint16(starts + s * 2);
        final delta = data.getUint16(deltas + s * 2);
        final rangeOffset = data.getUint16(ranges + s * 2);
        for (var c = start; c <= end && c != 0xFFFF; c++) {
          var glyph = 0;
          if (rangeOffset == 0) {
            glyph = (c + delta) & 0xFFFF;
          } else {
            final at = ranges + s * 2 + rangeOffset + (c - start) * 2;
            final raw = data.getUint16(at);
            glyph = raw == 0 ? 0 : (raw + delta) & 0xFFFF;
          }
          if (glyph != 0) mapped.add(c);
        }
      }
    } else if (format == 12) {
      final groups = data.getUint32(offset + 12);
      for (var g = 0; g < groups; g++) {
        final group = offset + 16 + g * 12;
        final start = data.getUint32(group);
        final end = data.getUint32(group + 4);
        for (var c = start; c <= end; c++) {
          mapped.add(c);
        }
      }
    }
  }
  return mapped;
}

void main() {
  final mapped = _mappedCodePoints(
    File('assets/fonts/Noto-COLRv1.ttf').readAsBytesSync(),
  );

  test('the bundled emoji font does not map the ASCII space', () {
    // Noto's own space is 1.25 em wide. On Android the space after an emoji
    // otherwise shapes in the emoji run and opens a wide gap ("👍 Едем");
    // without it, spaces come from the primary text font.
    expect(mapped, isNot(contains(0x20)));
  });

  test('the bundled emoji font still covers emoji and keycap bases', () {
    expect(mapped, containsAll(<int>[0x1F6A8, 0x1F602, 0x1F1EA, 0x2705]));
    expect(mapped, containsAll(<int>[0x23, 0x2A, 0x30, 0x39, 0x20E3]));
  });
}
