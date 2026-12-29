// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_input.dart';
import 'package:unboundchat/services/e2e/protocol/trusted_add_code.dart';

void main() {
  const code = 'K7F2-9QXD-M4PA-7RHT';
  test('display alphabet stays identical to the generator', () {
    expect(addCodeAlphabet, TrustedAddCode.alphabet);
  });
  for (final input in [
    code,
    code.toLowerCase(),
    'k7f29qxdm4pa7rht',
    ' k7f2   9qxd m4pa 7rht ',
    'k7f2_9qxd.m4pa-7rht',
    'k 7 f 2\n9 q x d\tm 4 p a 7 r h t',
    'Your device code is:\n$code\nEnter it on the other device.',
    'Use this code $code on your other device',
    'Code: k7f29qxdm4pa7rht.',
  ]) {
    test('normalizes $input', () {
      expect(normalizeAddCodeInput(input), code);
      expect(isCompleteAddCode(input), isTrue);
      expect(normalizeAddCodeInput(normalizeAddCodeInput(input)), code);
    });
  }
  for (final input in [
    '',
    'K7F2',
    code.substring(0, code.length - 1),
    '${code}A',
    '$code-A',
    '$code A',
    '$code ABCD',
    'K7F2-9QXD-M4PA-7RH!',
    'K7F2-9QXD-M4PA-7RH0',
    'K7F2-9QXD-M4PA-7RHO',
    'K7F2-9QXD-M4PA-7RHI',
    'K7F2-9QXD-M4PA-7RH1',
    'K7F2-9QXD-M4PA-7RHé',
    'K7F2/9QXD/M4PA/7RHT',
    'Choose $code or H4AB-CDEF-GHJK-LMNP.',
  ]) {
    test('does not silently repair invalid input $input', () {
      expect(isCompleteAddCode(input), isFalse);
      expect(isCompleteAddCode(normalizeAddCodeInput(input)), isFalse);
    });
  }
  test('every symbol and partial length is preserved without truncation', () {
    for (final symbol in addCodeAlphabet.split('')) {
      expect(isCompleteAddCode(symbol * 16), isTrue);
    }
    for (var length = 0; length <= 32; length++) {
      final input = 'A' * length;
      expect(normalizeAddCodeInput(input).replaceAll('-', ''), input);
      expect(isCompleteAddCode(input), length == 16);
    }
    expect(normalizeAddCodeInput('llllllllllllllll'), 'LLLL-LLLL-LLLL-LLLL');
  });
  test('QR payload is versioned and contains only the canonical code', () {
    expect(encodeAddCodePayload(code.toLowerCase()), 'ubc-add:1:$code');
    expect(decodeAddCodePayload(encodeAddCodePayload(code)), code);
    expect(decodeAddCodePayload('ubc-add:1:k7f2_9qxd.m4pa 7rht'), code);
    expect(() => encodeAddCodePayload('short'), throwsFormatException);
  });
  for (final payload in [
    code,
    'https://example.test/$code',
    'ubc-add:2:$code',
    'UBC-ADD:1:$code',
    'ubc-add:1:',
    'ubc-add:1:${code}A',
    'ubc-add:1:$code A',
    'ubc-add:1:$code ABCD',
    'ubc-add:1:$code:account',
    'ubc-add:1:Code: $code',
    'ubc-add:1:Your code is $code',
    'ubc-add:1:K7F2-9QXD-M4PA-7RH0',
  ]) {
    test('rejects foreign or malformed QR $payload', () {
      expect(decodeAddCodePayload(payload), isNull);
    });
  }
}
