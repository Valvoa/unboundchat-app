// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:async';
import 'dart:isolate';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Threshold for using isolate (bytes)
/// Below this, the overhead of spawning isolate isn't worth it
const int _isolateThreshold = 64 * 1024; // 64KB

/// Largest payload a failed worker isolate may re-run on the calling isolate.
///
/// Only payloads of at least [_isolateThreshold] reach the worker. Sync JSON
/// documents sit just above that and stay recoverable inline for a few frames;
/// attachments and backup archives run to megabytes, and re-running them on
/// the UI isolate after the worker failed (usually memory pressure) freezes
/// the app, so they fail closed with [CryptoIsolateUnavailableException].
const int mainThreadFallbackLimitBytes = 1024 * 1024; // 1 MiB

/// Runs one bounded crypto job and returns its result.
typedef CryptoIsolateRunner = Future<R> Function<R>(FutureOr<R> Function() job);

Future<R> _runInIsolate<R>(FutureOr<R> Function() job) => Isolate.run(job);

/// Test seam used to fail or inline the AES-GCM worker isolate.
@visibleForTesting
CryptoIsolateRunner cryptoIsolateRunnerForTesting = _runInIsolate;

/// Restores [cryptoIsolateRunnerForTesting] to the production runner.
@visibleForTesting
void resetCryptoIsolateRunnerForTesting() {
  cryptoIsolateRunnerForTesting = _runInIsolate;
}

/// The worker isolate failed on a payload above
/// [mainThreadFallbackLimitBytes], so the transform was not re-run inline.
final class CryptoIsolateUnavailableException
    with LoggableError
    implements Exception {
  const CryptoIsolateUnavailableException(this.byteCount, this.cause);

  final int byteCount;
  final Object cause;

  @override
  String get errorCode => AppErrorCode.cryptoIsolateUnavailable;

  @override
  Map<String, LogValue> get fields => {'byteCount': LogValue.count(byteCount)};

  @override
  String toString() =>
      'CryptoIsolateUnavailableException: worker failed on $byteCount bytes';
}

// Argon2id is deliberately serialized across sync, backup, and verifier
// callers. Each derivation reserves roughly 19 MiB, so unconstrained
// concurrency can exhaust memory on mobile devices.
Future<void> _argon2idTail = Future<void>.value();

/// RFC 9106 Argon2id parameters used for new password-derived keys.
///
/// [memoryKiB] is the number of 1 KiB blocks consumed by Argon2. The
/// production v1 profile follows OWASP's 19 MiB / 2 iteration minimum and
/// keeps parallelism at one for predictable mobile memory use.
@immutable
class Argon2idParameters {
  const Argon2idParameters({
    required this.memoryKiB,
    required this.iterations,
    required this.parallelism,
    this.keyLengthBytes = 32,
  }) : assert(memoryKiB >= 8 * parallelism),
       assert(iterations > 0),
       assert(parallelism > 0),
       assert(keyLengthBytes >= 4);

  final int memoryKiB;
  final int iterations;
  final int parallelism;
  final int keyLengthBytes;
}

const argon2idV1Parameters = Argon2idParameters(
  memoryKiB: 19 * 1024,
  iterations: 2,
  parallelism: 1,
);

/// Derives a memory-hard key with Argon2id.
///
/// `package:cryptography` implements Argon2id in Dart. Native platforms run
/// the memory- and CPU-intensive work in a worker isolate; platforms without
/// isolate support fall back to the current event loop.
Future<Uint8List> deriveArgon2idKeyInBackground({
  required Uint8List secret,
  required Uint8List salt,
  Argon2idParameters parameters = argon2idV1Parameters,
}) async {
  final predecessor = _argon2idTail;
  final release = Completer<void>();
  _argon2idTail = release.future;
  await predecessor;

  final stopwatch = Stopwatch()..start();
  AppLogger.instance.event(
    LogEvents.syncKeyDerivationTrace,
    fields: {
      'method': LogValue.token('argon2id'),
      'memoryKiB': LogValue.count(parameters.memoryKiB),
      'iterations': LogValue.count(parameters.iterations),
      'parallelism': LogValue.count(parameters.parallelism),
      'execution': LogValue.token(kIsWeb ? 'event_loop' : 'isolate'),
    },
  );

  try {
    final result = kIsWeb
        ? await _deriveArgon2id(secret, salt, parameters)
        : await Isolate.run(() => _deriveArgon2id(secret, salt, parameters));
    stopwatch.stop();
    AppLogger.instance.event(
      LogEvents.syncKeyDerivationOk,
      fields: {
        'method': LogValue.token('argon2id'),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token(kIsWeb ? 'event_loop' : 'isolate'),
      },
    );
    return result;
  } finally {
    if (!release.isCompleted) release.complete();
  }
}

Future<Uint8List> _deriveArgon2id(
  Uint8List secret,
  Uint8List salt,
  Argon2idParameters parameters,
) async {
  final algorithm = Argon2id(
    memory: parameters.memoryKiB,
    iterations: parameters.iterations,
    parallelism: parameters.parallelism,
    hashLength: parameters.keyLengthBytes,
  );
  final key = await algorithm.deriveKey(
    secretKey: SecretKey(secret),
    nonce: salt,
  );
  return Uint8List.fromList(await key.extractBytes());
}

/// PBKDF2 key derivation in a background isolate
///
/// PBKDF2 with 100k iterations is CPU-intensive (can take 200-500ms).
/// Running in an isolate prevents UI jank during login/setup.
Future<Uint8List> deriveKeyInBackground({
  required String passphrase,
  required Uint8List salt,
  int iterations = 100000,
  int keyLengthBytes = 32,
}) async {
  final stopwatch = Stopwatch()..start();
  AppLogger.instance.event(
    LogEvents.syncKeyDerivationTrace,
    fields: {
      'method': LogValue.token('pbkdf2'),
      'iterations': LogValue.count(iterations),
      'execution': LogValue.token('isolate'),
    },
  );

  try {
    // Isolate.run() handles async functions and returns futures properly
    final result = await Isolate.run(() async {
      final pbkdf2 = Pbkdf2(
        macAlgorithm: Hmac.sha256(),
        iterations: iterations,
        bits: keyLengthBytes * 8,
      );

      final secretKey = await pbkdf2.deriveKey(
        secretKey: SecretKey(utf8.encode(passphrase)),
        nonce: salt,
      );

      return Uint8List.fromList(await secretKey.extractBytes());
    });

    stopwatch.stop();
    AppLogger.instance.event(
      LogEvents.syncKeyDerivationOk,
      fields: {
        'method': LogValue.token('pbkdf2'),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token('isolate'),
      },
    );
    return result;
  } catch (e) {
    // Fallback for platforms where isolates don't work (web)
    AppLogger.instance.event(
      LogEvents.syncKeyDerivationDegraded,
      fields: {
        'method': LogValue.token('pbkdf2'),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token('isolate_fallback'),
      },
      error: e,
    );
    stopwatch.reset();
    stopwatch.start();

    final result = await _deriveKeyMainThread(
      passphrase: passphrase,
      salt: salt,
      iterations: iterations,
      keyLengthBytes: keyLengthBytes,
    );

    stopwatch.stop();
    AppLogger.instance.event(
      LogEvents.syncKeyDerivationOk,
      fields: {
        'method': LogValue.token('pbkdf2'),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token('main_thread_fallback'),
      },
    );
    return result;
  }
}

/// Main thread fallback for key derivation
Future<Uint8List> _deriveKeyMainThread({
  required String passphrase,
  required Uint8List salt,
  required int iterations,
  required int keyLengthBytes,
}) async {
  final pbkdf2 = Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: iterations,
    bits: keyLengthBytes * 8,
  );

  final secretKey = await pbkdf2.deriveKey(
    secretKey: SecretKey(utf8.encode(passphrase)),
    nonce: salt,
  );

  return Uint8List.fromList(await secretKey.extractBytes());
}

/// Encrypt large data (like attachments) in a background isolate
///
/// For data smaller than 64KB, runs on main thread to avoid isolate overhead.
/// For larger data, spawns isolate to prevent UI blocking. If the worker
/// fails, payloads up to [mainThreadFallbackLimitBytes] are re-run inline and
/// logged as degraded; larger ones throw [CryptoIsolateUnavailableException].
Future<({Uint8List ciphertext, Uint8List mac})> encryptInBackground({
  required Uint8List data,
  required Uint8List keyBytes,
  required Uint8List nonce,
  Uint8List? associatedData,
}) async {
  final dataSize = data.length;
  final stopwatch = Stopwatch()..start();

  // For small data, main thread is faster (no isolate overhead)
  if (dataSize < _isolateThreshold) {
    final result = await _encryptMainThread(
      data: data,
      keyBytes: keyBytes,
      nonce: nonce,
      associatedData: associatedData,
    );
    stopwatch.stop();
    AppLogger.instance.event(
      LogEvents.syncCryptoTransformTrace,
      fields: {
        'operation': LogValue.token('encrypt'),
        'byteCount': LogValue.count(dataSize),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token('main_thread'),
      },
    );
    return result;
  }

  AppLogger.instance.event(
    LogEvents.syncCryptoTransformTrace,
    fields: {
      'operation': LogValue.token('encrypt'),
      'byteCount': LogValue.count(dataSize),
      'execution': LogValue.token('isolate'),
    },
  );

  try {
    final result = await cryptoIsolateRunnerForTesting(() async {
      final aesGcm = AesGcm.with256bits();
      final secretKey = SecretKey(keyBytes);

      final secretBox = await aesGcm.encrypt(
        data,
        secretKey: secretKey,
        nonce: nonce,
        aad: associatedData ?? const <int>[],
      );

      return (
        ciphertext: Uint8List.fromList(secretBox.cipherText),
        mac: Uint8List.fromList(secretBox.mac.bytes),
      );
    });

    stopwatch.stop();
    AppLogger.instance.event(
      LogEvents.syncCryptoTransformOk,
      fields: {
        'operation': LogValue.token('encrypt'),
        'byteCount': LogValue.count(dataSize),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token('isolate'),
      },
    );
    return result;
  } catch (e, stackTrace) {
    final fallback = dataSize <= mainThreadFallbackLimitBytes;
    AppLogger.instance.event(
      LogEvents.syncCryptoTransformDegraded,
      fields: {
        'operation': LogValue.token('encrypt'),
        'byteCount': LogValue.count(dataSize),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token(
          fallback ? 'isolate_fallback' : 'isolate_failed_oversized',
        ),
      },
      error: e,
    );
    if (!fallback) {
      Error.throwWithStackTrace(
        CryptoIsolateUnavailableException(dataSize, e),
        stackTrace,
      );
    }
    stopwatch.reset();
    stopwatch.start();

    final result = await _encryptMainThread(
      data: data,
      keyBytes: keyBytes,
      nonce: nonce,
      associatedData: associatedData,
    );
    stopwatch.stop();
    AppLogger.instance.event(
      LogEvents.syncCryptoTransformDegraded,
      fields: {
        'operation': LogValue.token('encrypt'),
        'byteCount': LogValue.count(dataSize),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token('main_thread_fallback'),
      },
    );
    return result;
  }
}

/// Main thread encryption fallback
Future<({Uint8List ciphertext, Uint8List mac})> _encryptMainThread({
  required Uint8List data,
  required Uint8List keyBytes,
  required Uint8List nonce,
  Uint8List? associatedData,
}) async {
  final aesGcm = AesGcm.with256bits();
  final secretKey = SecretKey(keyBytes);

  final secretBox = await aesGcm.encrypt(
    data,
    secretKey: secretKey,
    nonce: nonce,
    aad: associatedData ?? const <int>[],
  );

  return (
    ciphertext: Uint8List.fromList(secretBox.cipherText),
    mac: Uint8List.fromList(secretBox.mac.bytes),
  );
}

/// Decrypt large data (like attachments) in a background isolate
///
/// For data smaller than 64KB, runs on main thread to avoid isolate overhead.
/// For larger data, spawns isolate to prevent UI blocking. If the worker
/// fails, payloads up to [mainThreadFallbackLimitBytes] are re-run inline and
/// logged as degraded; larger ones throw [CryptoIsolateUnavailableException].
Future<Uint8List> decryptInBackground({
  required Uint8List ciphertext,
  required Uint8List mac,
  required Uint8List keyBytes,
  required Uint8List nonce,
  Uint8List? associatedData,
}) async {
  final dataSize = ciphertext.length;
  final stopwatch = Stopwatch()..start();

  // For small data, main thread is faster (no isolate overhead)
  if (dataSize < _isolateThreshold) {
    final result = await _decryptMainThread(
      ciphertext: ciphertext,
      mac: mac,
      keyBytes: keyBytes,
      nonce: nonce,
      associatedData: associatedData,
    );
    stopwatch.stop();
    AppLogger.instance.event(
      LogEvents.syncCryptoTransformTrace,
      fields: {
        'operation': LogValue.token('decrypt'),
        'byteCount': LogValue.count(dataSize),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token('main_thread'),
      },
    );
    return result;
  }

  AppLogger.instance.event(
    LogEvents.syncCryptoTransformTrace,
    fields: {
      'operation': LogValue.token('decrypt'),
      'byteCount': LogValue.count(dataSize),
      'execution': LogValue.token('isolate'),
    },
  );

  try {
    final result = await cryptoIsolateRunnerForTesting(() async {
      final aesGcm = AesGcm.with256bits();
      final secretKey = SecretKey(keyBytes);

      final secretBox = SecretBox(ciphertext, nonce: nonce, mac: Mac(mac));

      final decrypted = await aesGcm.decrypt(
        secretBox,
        secretKey: secretKey,
        aad: associatedData ?? const <int>[],
      );

      return Uint8List.fromList(decrypted);
    });

    stopwatch.stop();
    AppLogger.instance.event(
      LogEvents.syncCryptoTransformOk,
      fields: {
        'operation': LogValue.token('decrypt'),
        'byteCount': LogValue.count(dataSize),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token('isolate'),
      },
    );
    return result;
  } catch (e, stackTrace) {
    // Check if it's an authentication error (wrong key) vs isolate error
    if (e is SecretBoxAuthenticationError) {
      rethrow;
    }
    final fallback = dataSize <= mainThreadFallbackLimitBytes;
    AppLogger.instance.event(
      LogEvents.syncCryptoTransformDegraded,
      fields: {
        'operation': LogValue.token('decrypt'),
        'byteCount': LogValue.count(dataSize),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token(
          fallback ? 'isolate_fallback' : 'isolate_failed_oversized',
        ),
      },
      error: e,
    );
    if (!fallback) {
      Error.throwWithStackTrace(
        CryptoIsolateUnavailableException(dataSize, e),
        stackTrace,
      );
    }
    stopwatch.reset();
    stopwatch.start();

    final result = await _decryptMainThread(
      ciphertext: ciphertext,
      mac: mac,
      keyBytes: keyBytes,
      nonce: nonce,
      associatedData: associatedData,
    );
    stopwatch.stop();
    AppLogger.instance.event(
      LogEvents.syncCryptoTransformDegraded,
      fields: {
        'operation': LogValue.token('decrypt'),
        'byteCount': LogValue.count(dataSize),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        'execution': LogValue.token('main_thread_fallback'),
      },
    );
    return result;
  }
}

/// Main thread decryption fallback
Future<Uint8List> _decryptMainThread({
  required Uint8List ciphertext,
  required Uint8List mac,
  required Uint8List keyBytes,
  required Uint8List nonce,
  Uint8List? associatedData,
}) async {
  final aesGcm = AesGcm.with256bits();
  final secretKey = SecretKey(keyBytes);

  final secretBox = SecretBox(ciphertext, nonce: nonce, mac: Mac(mac));

  final decrypted = await aesGcm.decrypt(
    secretBox,
    secretKey: secretKey,
    aad: associatedData ?? const <int>[],
  );

  return Uint8List.fromList(decrypted);
}

/// Check if data is large enough to benefit from isolate processing
bool shouldUseIsolate(int dataSize) => dataSize >= _isolateThreshold;

/// PBKDF2 is CPU-bound and must not block Flutter's root isolate.
Future<Uint8List> derivePbkdf2KeyInIsolate({
  required List<int> secretKeyBytes,
  required List<int> nonce,
  required int iterations,
  required int bits,
}) {
  return Isolate.run(() async {
    final algorithm = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: iterations,
      bits: bits,
    );
    final key = await algorithm.deriveKey(
      secretKey: SecretKey(secretKeyBytes),
      nonce: nonce,
    );
    return Uint8List.fromList(await key.extractBytes());
  });
}

/// Keeps callers on the existing [Pbkdf2.deriveKey] shape while offloading work.
final class IsolatePbkdf2 {
  const IsolatePbkdf2({required this.iterations, required this.bits});

  final int iterations;
  final int bits;

  Future<SecretKey> deriveKey({
    required SecretKey secretKey,
    required List<int> nonce,
  }) async {
    final derivedBytes = await derivePbkdf2KeyInIsolate(
      secretKeyBytes: await secretKey.extractBytes(),
      nonce: nonce,
      iterations: iterations,
      bits: bits,
    );
    return SecretKey(derivedBytes);
  }
}
