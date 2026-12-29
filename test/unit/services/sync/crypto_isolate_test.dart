// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart';

void main() {
  test('isolate PBKDF2 matches the RFC 7914 64-byte vector', () async {
    const algorithm = IsolatePbkdf2(iterations: 1, bits: 64 * 8);
    final key = await algorithm.deriveKey(
      secretKey: SecretKey(utf8.encode('passwd')),
      nonce: utf8.encode('salt'),
    );
    final derived = await key.extractBytes();

    expect(derived, <int>[
      0x55,
      0xac,
      0x04,
      0x6e,
      0x56,
      0xe3,
      0x08,
      0x9f,
      0xec,
      0x16,
      0x91,
      0xc2,
      0x25,
      0x44,
      0xb6,
      0x05,
      0xf9,
      0x41,
      0x85,
      0x21,
      0x6d,
      0xde,
      0x04,
      0x65,
      0xe6,
      0x8b,
      0x9d,
      0x57,
      0xc2,
      0x0d,
      0xac,
      0xbc,
      0x49,
      0xca,
      0x9c,
      0xcc,
      0xf1,
      0x79,
      0xb6,
      0x45,
      0x99,
      0x16,
      0x64,
      0xb3,
      0x9d,
      0x77,
      0xef,
      0x31,
      0x7c,
      0x71,
      0xb8,
      0x45,
      0xb1,
      0xe3,
      0x0b,
      0xd5,
      0x09,
      0x11,
      0x20,
      0x41,
      0xd3,
      0xa1,
      0x97,
      0x83,
    ]);
  });

  group('AES-GCM worker isolate failure', () {
    final key = Uint8List.fromList(List.filled(32, 7));
    final nonce = Uint8List.fromList(List.filled(12, 3));
    late List<String> lines;
    late int workerRuns;

    setUp(() {
      lines = [];
      workerRuns = 0;
      AppLogger.instance.installSessionSink(lines.add);
      cryptoIsolateRunnerForTesting = <R>(job) async {
        workerRuns++;
        throw StateError('synthetic isolate spawn failure');
      };
    });
    tearDown(() {
      AppLogger.instance.clearSessionSink();
      resetCryptoIsolateRunnerForTesting();
    });

    List<String> transformLines() =>
        lines.where((line) => line.contains('crypto_transform')).toList();

    Future<SecretBox> reference(Uint8List data) => AesGcm.with256bits().encrypt(
      data,
      secretKey: SecretKey(key),
      nonce: nonce,
    );

    test('in-limit encrypt and decrypt fall back as degraded', () async {
      final data = Uint8List(64 * 1024 + 1)..fillRange(0, 64 * 1024 + 1, 9);
      final expected = await reference(data);

      final sealed = await encryptInBackground(
        data: data,
        keyBytes: key,
        nonce: nonce,
      );
      expect(sealed.ciphertext, expected.cipherText);
      expect(sealed.mac, expected.mac.bytes);
      final opened = await decryptInBackground(
        ciphertext: sealed.ciphertext,
        mac: sealed.mac,
        keyBytes: key,
        nonce: nonce,
      );
      expect(opened, data);

      expect(workerRuns, 2);
      final events = transformLines();
      expect(
        events.where((l) => l.contains(LogEvents.syncCryptoTransformOk.id)),
        isEmpty,
      );
      final fallbacks = events
          .where(
            (l) =>
                l.contains(LogEvents.syncCryptoTransformDegraded.id) &&
                l.contains('execution=main_thread_fallback'),
          )
          .toList();
      expect(fallbacks, hasLength(2));
      expect(fallbacks[0], contains('operation=encrypt'));
      expect(fallbacks[1], contains('operation=decrypt'));
    });

    test('oversized payloads fail closed without a UI-isolate run', () async {
      final data = Uint8List(mainThreadFallbackLimitBytes + 1);
      final expected = await reference(data);

      await expectLater(
        encryptInBackground(data: data, keyBytes: key, nonce: nonce),
        throwsA(
          isA<CryptoIsolateUnavailableException>()
              .having((e) => e.byteCount, 'byteCount', data.length)
              .having((e) => e.cause, 'cause', isA<StateError>()),
        ),
      );
      await expectLater(
        decryptInBackground(
          ciphertext: Uint8List.fromList(expected.cipherText),
          mac: Uint8List.fromList(expected.mac.bytes),
          keyBytes: key,
          nonce: nonce,
        ),
        throwsA(isA<CryptoIsolateUnavailableException>()),
      );

      expect(workerRuns, 2);
      final events = transformLines();
      expect(
        events.where((l) => l.contains('execution=main_thread_fallback')),
        isEmpty,
      );
      expect(
        events.where((l) => l.contains('execution=isolate_failed_oversized')),
        hasLength(2),
      );
      expect(
        events.where((l) => l.contains(LogEvents.syncCryptoTransformOk.id)),
        isEmpty,
      );
    });

    test('a healthy worker still reports ok', () async {
      cryptoIsolateRunnerForTesting = <R>(job) async {
        workerRuns++;
        return await job();
      };
      final data = Uint8List(mainThreadFallbackLimitBytes + 1);
      await encryptInBackground(data: data, keyBytes: key, nonce: nonce);
      expect(workerRuns, 1);
      final ok = transformLines()
          .where((l) => l.contains(LogEvents.syncCryptoTransformOk.id))
          .toList();
      expect(ok, hasLength(1));
      expect(ok.single, contains('execution=isolate'));
      expect(
        transformLines().where(
          (l) => l.contains(LogEvents.syncCryptoTransformDegraded.id),
        ),
        isEmpty,
      );
    });
  });
}
