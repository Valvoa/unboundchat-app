// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_input_number.dart';

void main() {
  test('accepts comma and dot decimals without changing magnitude', () {
    for (final text in ['1,5', '1.5', ' 1,5 ', '\u00a01,5\u202f']) {
      expect(parseUiInputNumber(text), 1.5, reason: text);
    }
    expect(parseUiInputNumber(',5'), 0.5);
    expect(parseUiInputNumber('.5'), 0.5);
    expect(parseUiInputNumber('-0,5'), -0.5);
    expect(parseUiInputNumber('+1,5'), 1.5);
    expect(parseUiInputNumber('1,25'), 1.25);
    expect(parseUiInputNumber('0,1234'), 0.1234);
    expect(parseUiInputNumber('1.234'), 1.234);
    expect(parseUiInputNumber('0'), 0);
    expect(parseUiInputNumber('1e2'), 100);
    expect(parseUiInputNumber('1,5e-2'), 0.015);
  });
  test('rejects grouping, incomplete edits, garbage and nonfinite values', () {
    for (final text in [
      '1,',
      '1.',
      ',',
      '.',
      '',
      ' ',
      'garbage',
      '--1',
      '1,5x',
      '1.234,5',
      '1,234.5',
      // Fifteen hundred in English, one and a half in Russian: ask again.
      '1,500',
      '12,345',
      '-1,000',
      '1,234,567',
      '1.234.567',
      '1 000,5',
      '1\u00a0000,5',
      '1\u202f000,5',
      '1 5',
      'NaN',
      'Infinity',
      '-Infinity',
      '1e999',
    ]) {
      expect(parseUiInputNumber(text), isNull, reason: text);
    }
  });
}
