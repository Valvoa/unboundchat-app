// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/utf16_sanitizer.dart';

void main() {
  group('Utf16Sanitizer', () {
    test('leaves valid text unchanged', () {
      const input = 'hello \u{1F44B}';

      expect(identical(Utf16Sanitizer.repair(input), input), isTrue);
    });

    test('replaces unpaired surrogate units', () {
      final replacement = String.fromCharCode(0xFFFD);
      final input =
          'a${String.fromCharCode(0xD83D)}b'
          '${String.fromCharCode(0xDC4B)}c';

      expect(Utf16Sanitizer.repair(input), 'a${replacement}b${replacement}c');
    });

    test('preserves valid surrogate pairs', () {
      final input = String.fromCharCodes([0xD83D, 0xDC4B]);

      expect(Utf16Sanitizer.repair(input), input);
    });

    group('prepareForTextLayout', () {
      test('leaves safe display text unchanged', () {
        const input = 'hello \u{1F44B}\nworld';

        expect(
          identical(Utf16Sanitizer.prepareForTextLayout(input), input),
          isTrue,
        );
      });

      test('repairs unpaired surrogate units', () {
        final replacement = String.fromCharCode(0xFFFD);
        final input = 'a${String.fromCharCode(0xD83D)}b';

        expect(Utf16Sanitizer.prepareForTextLayout(input), 'a${replacement}b');
      });

      test('normalizes carriage returns and non-display controls', () {
        const input = 'a\r\nb\rc\u0000d\u0085e\tf';

        expect(Utf16Sanitizer.prepareForTextLayout(input), 'a\nb\nc d e\tf');
      });

      test('inserts soft breaks into long unbroken runs', () {
        expect(
          Utf16Sanitizer.prepareForTextLayout('abcdefghi', maxUnbrokenRun: 3),
          'abc\u200Bdef\u200Bghi',
        );
      });

      test('does not split valid surrogate pairs when inserting breaks', () {
        const input = 'ab\u{1F44B}cd';

        expect(
          Utf16Sanitizer.prepareForTextLayout(input, maxUnbrokenRun: 3),
          'ab\u{1F44B}\u200Bcd',
        );
      });
    });
  });
}
