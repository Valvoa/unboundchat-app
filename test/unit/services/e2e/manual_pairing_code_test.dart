// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_code.dart';

void main() {
  final vector =
      jsonDecode(
            File('protocol/vectors/manual-pairing-v1.json').readAsStringSync(),
          )
          as Map<String, dynamic>;
  final v = vector['value'] as Map<String, dynamic>;
  Future<String> encode({String? origin, int? expires}) =>
      encodeManualPairingCode(
        origin: origin ?? v['origin'],
        operationId: v['operationId'],
        setupHash: v['setupHash'],
        secret: v['secret'],
        candidateToken: v['candidateToken'],
        expires: expires ?? v['expires'],
        now: vector['now'],
      );
  test('Dart clipboard code matches the frozen TypeScript vector', () async {
    expect(await encode(), vector['code']);
  });
  test('reject expired and overlong validity windows', () async {
    for (final expires in [
      vector['now'] as int,
      (vector['now'] as int) + 600001,
    ]) {
      await expectLater(encode(expires: expires), throwsFormatException);
    }
  });
  test('reject noncanonical, insecure and shell-active origins', () async {
    for (final origin in [
      'http://mailbox.example',
      'https://mailbox.example/',
      'https://user@mailbox.example',
      'https://mailbox.example:443',
      'https://mailbox.example?x=1',
      'https://MAILBOX.example',
    ]) {
      await expectLater(encode(origin: origin), throwsFormatException);
    }
  });
}
