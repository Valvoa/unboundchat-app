// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_kind.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_text.dart';

Uint8List _bytes(String source) => Uint8List.fromList(utf8.encode(source));

void main() {
  group('decodeMediaPreviewText', () {
    test('splits on every line ending and keeps an empty file previewable', () {
      final document = decodeMediaPreviewText(_bytes('a\nb\r\nc\rd'));
      expect(document!.rows, ['a', 'b', 'c', 'd']);
      expect(decodeMediaPreviewText(_bytes(''))!.rows, ['']);
    });

    test('bad UTF-8 does not throw and survives a small share of it', () {
      final bytes = Uint8List.fromList([
        ...utf8.encode('the quick brown fox jumps over the lazy dog'),
        0xC3,
      ]);
      final document = decodeMediaPreviewText(bytes);
      expect(document, isNotNull);
      expect(document!.rows.single, startsWith('the quick brown fox'));
    });

    test('mostly-bad bytes are reported as not previewable', () {
      final bytes = Uint8List.fromList(List<int>.filled(64, 0xC3));
      expect(decodeMediaPreviewText(bytes), isNull);
    });

    test('a NUL in the sniffed head means binary', () {
      final head = Uint8List.fromList([...utf8.encode('MZ'), 0, 0x90, 0x41]);
      expect(decodeMediaPreviewText(head), isNull);
      expect(decodeMediaPreviewString(head), isNull);

      // Past the sniff window the byte is no longer looked for, which is the
      // deliberate bound on how much of a large file is inspected.
      final late = Uint8List.fromList([
        ...utf8.encode('x' * (mediaPreviewBinarySniffBytes + 1)),
        0,
      ]);
      expect(decodeMediaPreviewText(late), isNotNull);
    });

    test('JSON is pretty-printed only when it parses', () {
      final pretty = decodeMediaPreviewText(
        _bytes('{"b":1,"a":[2,3]}'),
        kind: MediaPreviewKind.json,
      );
      expect(pretty!.prettyPrinted, isTrue);
      expect(pretty.rows.first, '{');
      expect(pretty.rows.length, greaterThan(1));

      final raw = decodeMediaPreviewText(
        _bytes('{"b":1,'),
        kind: MediaPreviewKind.json,
      );
      expect(raw!.prettyPrinted, isFalse);
      expect(raw.rows, ['{"b":1,']);
    });

    test('a kind other than JSON is never reformatted', () {
      final document = decodeMediaPreviewText(
        _bytes('{"b":1}'),
        kind: MediaPreviewKind.text,
      );
      expect(document!.prettyPrinted, isFalse);
      expect(document.rows, ['{"b":1}']);
    });

    test('one enormous line becomes bounded display rows', () {
      final source = 'x' * (mediaPreviewMaximumRowLength * 2 + 7);
      final document = decodeMediaPreviewText(_bytes(source))!;
      expect(document.rows, hasLength(3));
      expect(document.rows.first.length, mediaPreviewMaximumRowLength);
      expect(document.rows.last.length, 7);
      expect(document.rows.join(), source);
      expect(document.longestRowLength, mediaPreviewMaximumRowLength);
    });

    test('a two mebibyte file decodes without a throw', () {
      final line = '${'a' * 63}\n';
      final source = line * (mediaPreviewTextMaximumBytes ~/ line.length);
      final document = decodeMediaPreviewText(_bytes(source));
      expect(document, isNotNull);
      expect(document!.rows.length, greaterThan(32000));
    });
  });
}
