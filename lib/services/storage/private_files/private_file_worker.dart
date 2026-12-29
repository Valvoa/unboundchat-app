// SPDX-License-Identifier: MIT
part of 'private_file_envelope.dart';

/// Bounded adapter around AES-256-GCM for one envelope record.
/// The envelope owns framing, sequencing and keys; workers never own paths.
///
/// This deliberately does not reuse `lib/services/sync/crypto_isolate.dart`.
/// That path emits a trace event per transform, so a single large object would
/// emit two sync-namespaced events per 256 KiB record (thousands for a
/// multi-gigabyte file), and on an isolate failure it silently re-runs the
/// transform on the UI isolate. Private files are per-object work under a
/// key the caller is trying to keep off the UI isolate, so this worker emits
/// nothing per record and, when the worker isolate cannot run, fails with a
/// typed code instead of quietly degrading.
final class _PrivateFileWorker {
  static const maximumChunkBytes = privateFileChunkBytes;

  /// Below this size the isolate hand-off costs more than the transform. The
  /// split is by payload size and fixed in advance; it is never a reaction to
  /// a failed isolate, so an unavailable worker stays an error, not a downgrade.
  static const _isolateThresholdBytes = 64 * 1024;

  /// [key] stays a [SecretKey] so this layer never holds raw key bytes; the
  /// derivation pins its length, which no synchronous check here can restate.
  Future<({Uint8List ciphertext, Uint8List mac})> encrypt({
    required Uint8List bytes,
    required SecretKey key,
    required Uint8List nonce,
    required Uint8List aad,
  }) {
    _check(bytes.length, nonce);
    return _run(bytes.length, () async {
      final sealed = await AesGcm.with256bits().encrypt(
        bytes,
        secretKey: key,
        nonce: nonce,
        aad: aad,
      );
      return (
        ciphertext: Uint8List.fromList(sealed.cipherText),
        mac: Uint8List.fromList(sealed.mac.bytes),
      );
    });
  }

  Future<Uint8List> decrypt({
    required Uint8List bytes,
    required Uint8List mac,
    required SecretKey key,
    required Uint8List nonce,
    required Uint8List aad,
  }) {
    _check(bytes.length, nonce);
    if (mac.length != 16) {
      throw const PrivateFileException(
        AppErrorCode.privateFileCipherInputInvalid,
      );
    }
    return _run(bytes.length, () async {
      final opened = await AesGcm.with256bits().decrypt(
        SecretBox(bytes, nonce: nonce, mac: Mac(mac)),
        secretKey: key,
        aad: aad,
      );
      return Uint8List.fromList(opened);
    });
  }

  Future<T> _run<T>(int size, Future<T> Function() transform) async {
    try {
      return size < _isolateThresholdBytes
          ? await transform()
          : await Isolate.run(transform);
    } catch (error) {
      // A rejected tag is the format's verdict on the bytes, not a failure of
      // the worker; anything else means the transform never ran, and this
      // codec refuses to re-run it on the UI isolate to hide that.
      if (error is SecretBoxAuthenticationError) {
        throw const PrivateFileException(
          AppErrorCode.privateFileAuthenticationFailed,
        );
      }
      if (error is PrivateFileException) rethrow;
      throw const PrivateFileException(
        AppErrorCode.privateFileWorkerUnavailable,
      );
    }
  }

  void _check(int size, Uint8List nonce) {
    if (size > maximumChunkBytes || nonce.length != 12) {
      throw const PrivateFileException(
        AppErrorCode.privateFileCipherInputInvalid,
      );
    }
  }
}
