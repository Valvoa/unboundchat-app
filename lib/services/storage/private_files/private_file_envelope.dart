// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/storage/private_file_store.dart';
import 'private_file_bytes.dart';
import 'private_file_keys.dart';

part 'private_file_worker.dart';

/// Inactive authenticated format seam. The engine verifies whole envelopes
/// before publishing a read, then replays bounded authenticated records.
/// [open] remains an explicitly bounded whole-memory convenience.
///
/// The framing (64-byte header, 16-byte record prefix, length-prefixed AAD,
/// per-record nonce and the authenticated terminal digest record) intentionally
/// mirrors `lib/services/hermes/hermes_media_backup_codec.dart`. It is a
/// deliberate copy, not an accident: the Hermes bytes are a live production
/// format that cannot be refactored under an inactive seam. The two framings
/// must be unified behind one shared implementation in a later phase, once this
/// seam has a real store and the Hermes vault can be migrated with it. Until
/// then the golden-byte test in
/// `test/unit/services/storage/private_file_envelope_test.dart` pins these
/// bytes so the copy cannot drift silently.
final class PrivateFileEnvelope {
  PrivateFileEnvelope({required PrivateFileKeys keys}) : _keys = keys;
  final PrivateFileKeys _keys;
  final _worker = _PrivateFileWorker();
  static const chunkBytes = privateFileChunkBytes;
  static const headerBytes = 64;

  /// Writes an entirely new attempt. Salt and nonce prefix are generated here,
  /// never accepted from callers, so retry cannot resume a partial nonce stream.
  /// Each source event must contain at most [chunkBytes] bytes.
  Future<PrivateFileProof> write({
    required PrivateFileBinding binding,
    required Stream<List<int>> source,
    required Future<void> Function(Uint8List ciphertext) append,
  }) async {
    final header = _header(binding);
    final input = PrivateFileBytes(source);
    try {
      return await _keys.withKey(
        binding,
        Uint8List.sublistView(header, 28, 44),
        (key) async {
          final plainDigest = _Digest();
          final cipherDigest = _Digest();
          var written = 0;
          Future<void> emit(Uint8List bytes) async {
            await append(bytes);
            cipherDigest.addBytes(bytes);
            written += bytes.length;
          }

          await emit(header);
          final count = _count(binding.logicalLength);
          for (var index = 0; index <= count; index++) {
            final terminal = index == count;
            final length = terminal
                ? 32
                : min(chunkBytes, binding.logicalLength - index * chunkBytes);
            late Uint8List plain;
            if (terminal) {
              if (await input.read(1, allowEof: true) != null) {
                throw const PrivateFileException(
                  AppErrorCode.privateFileEnvelopeTrailingData,
                );
              }
              plain = Uint8List.fromList(plainDigest.finish().bytes);
            } else {
              plain = (await input.read(length))!;
              plainDigest.addBytes(plain);
            }
            try {
              final prefix = _prefix(index, length, terminal);
              final sealed = await _worker.encrypt(
                bytes: plain,
                key: key,
                nonce: _nonce(header, index),
                aad: _aad(binding, header, prefix),
              );
              await emit(prefix);
              await emit(sealed.ciphertext);
              await emit(sealed.mac);
            } finally {
              plain.fillRange(0, plain.length, 0);
            }
          }
          return PrivateFileProof(
            logicalSha256: plainDigest.finish().toString(),
            ciphertextSha256: cipherDigest.finish().toString(),
            ciphertextLength: written,
          );
        },
      );
    } finally {
      await input.cancel();
    }
  }

  /// Authenticates every header/record/final digest and rejects trailing bytes
  /// before returning a proof. Decrypted chunks never leave this method.
  /// Each ciphertext source event must contain at most [chunkBytes] bytes.
  Future<PrivateFileProof> verify({
    required PrivateFileBinding binding,
    required Stream<List<int>> source,
    int keyId = 1,
  }) async =>
      (await _authenticate(binding: binding, source: source, keyId: keyId)).$1;

  /// Holds plaintext privately until the terminal digest and EOF authenticate.
  /// The store owns and clears this buffer when the read lease closes.
  Future<(PrivateFileProof, Uint8List)> open({
    required PrivateFileBinding binding,
    required Stream<List<int>> source,
    int keyId = 1,
  }) async {
    if (binding.logicalLength > 64 * 1024 * 1024) {
      throw const PrivateFileException(AppErrorCode.privateFileReadTooLarge);
    }
    final result = await _authenticate(
      binding: binding,
      source: source,
      collect: true,
      keyId: keyId,
    );
    return (result.$1, result.$2!);
  }

  /// Replays a previously verified descriptor with one authenticated plaintext
  /// record outstanding at a time. The callback is awaited before its buffer is
  /// erased. A changed record fails before delivery; terminal/proof mutation can
  /// fail after a valid prefix was delivered, and cannot retract that prefix.
  /// Native immutability and the caller's full first verification remain required.
  Future<PrivateFileProof> replay({
    required PrivateFileBinding binding,
    required Stream<List<int>> source,
    required PrivateFileProof expected,
    required Future<void> Function(Uint8List record) deliver,
    int keyId = 1,
  }) async {
    final proof = (await _authenticate(
      binding: binding,
      source: source,
      keyId: keyId,
      onRecord: deliver,
    )).$1;
    if (!_sameProof(proof, expected)) {
      throw const PrivateFileException(
        AppErrorCode.privateFileAuthenticationFailed,
      );
    }
    return proof;
  }

  /// Writes only into a caller-owned hidden candidate. The candidate must not
  /// become a consumer path until this method's full authentication, proof,
  /// native flush and actual close all succeed. Budget is checked before reads.
  Future<PrivateFileProof> decryptCandidate({
    required PrivateFileBinding binding,
    required Stream<List<int>> source,
    required PrivateFileProof expected,
    required int maximumPlaintextBytes,
    required Future<void> Function(Uint8List record) append,
    int keyId = 1,
  }) {
    if (maximumPlaintextBytes < 0 ||
        binding.logicalLength > maximumPlaintextBytes) {
      throw const PrivateFileException(AppErrorCode.privateFileReadTooLarge);
    }
    return replay(
      binding: binding,
      source: source,
      expected: expected,
      deliver: append,
      keyId: keyId,
    );
  }

  bool _sameProof(PrivateFileProof actual, PrivateFileProof expected) =>
      actual.logicalSha256 == expected.logicalSha256 &&
      actual.ciphertextSha256 == expected.ciphertextSha256 &&
      actual.ciphertextLength == expected.ciphertextLength;

  Future<(PrivateFileProof, Uint8List?)> _authenticate({
    required PrivateFileBinding binding,
    required Stream<List<int>> source,
    bool collect = false,
    int keyId = 1,
    Future<void> Function(Uint8List record)? onRecord,
  }) async {
    final output = collect ? Uint8List(binding.logicalLength) : null;
    var outputOffset = 0;
    var complete = false;
    final input = PrivateFileBytes(source);
    try {
      final header = (await input.read(headerBytes))!;
      _validateHeader(header, binding, keyId);
      return await _keys.withKey(
        binding,
        Uint8List.sublistView(header, 28, 44),
        (key) async {
          final plainDigest = _Digest();
          final cipherDigest = _Digest()..addBytes(header);
          var read = headerBytes;
          Future<Uint8List> take(int length) async {
            final bytes = (await input.read(length))!;
            cipherDigest.addBytes(bytes);
            read += bytes.length;
            return bytes;
          }

          final count = _count(binding.logicalLength);
          for (var index = 0; index <= count; index++) {
            final terminal = index == count;
            final length = terminal
                ? 32
                : min(chunkBytes, binding.logicalLength - index * chunkBytes);
            final prefix = await take(16);
            if (!_same(prefix, _prefix(index, length, terminal))) {
              throw const PrivateFileException(
                AppErrorCode.privateFileAuthenticationFailed,
              );
            }
            final cipher = await take(length);
            final mac = await take(16);
            final plain = await _worker.decrypt(
              bytes: cipher,
              mac: mac,
              key: key,
              nonce: _nonce(header, index),
              aad: _aad(binding, header, prefix, keyId),
            );
            try {
              if (terminal) {
                if (!_same(plain, plainDigest.finish().bytes)) {
                  throw const PrivateFileException(
                    AppErrorCode.privateFileAuthenticationFailed,
                  );
                }
              } else {
                plainDigest.addBytes(plain);
                if (onRecord != null) await onRecord(plain);
                if (output != null) {
                  output.setRange(
                    outputOffset,
                    outputOffset + plain.length,
                    plain,
                  );
                  outputOffset += plain.length;
                }
              }
            } finally {
              plain.fillRange(0, plain.length, 0);
            }
          }
          if (await input.read(1, allowEof: true) != null) {
            throw const PrivateFileException(
              AppErrorCode.privateFileEnvelopeTrailingData,
            );
          }
          final proof = PrivateFileProof(
            logicalSha256: plainDigest.finish().toString(),
            ciphertextSha256: cipherDigest.finish().toString(),
            ciphertextLength: read,
          );
          complete = true;
          return (proof, output);
        },
        keyId: keyId,
      );
    } finally {
      if (!complete) output?.fillRange(0, output.length, 0);
      await input.cancel();
    }
  }

  static int _count(int size) => (size + chunkBytes - 1) ~/ chunkBytes;

  static Uint8List _header(PrivateFileBinding binding) {
    final bytes = Uint8List(headerBytes);
    final data = ByteData.sublistView(bytes);
    bytes.setRange(0, 4, ascii.encode('UCPF'));
    bytes[4] = 1; // Format version.
    bytes[5] = 1; // AES-256-GCM.
    data.setUint16(6, headerBytes);
    data.setUint32(8, chunkBytes);
    data.setUint64(12, binding.logicalLength);
    data.setUint32(20, _count(binding.logicalLength));
    data.setUint32(24, 1); // Existing SQLCipher owner root, derivation v1.
    final random = Random.secure();
    for (var i = 28; i < 52; i++) {
      bytes[i] = random.nextInt(256);
    }
    return bytes;
  }

  /// Separates "this build cannot read that format" from "these bytes are not
  /// the object the manifest promised". Unknown magic, format version, cipher
  /// suite, geometry or root key id is a version problem; everything else the
  /// header claims is part of the authenticated binding.
  static void _validateHeader(
    Uint8List bytes,
    PrivateFileBinding binding,
    int keyId,
  ) {
    final data = ByteData.sublistView(bytes);
    if (!_same(bytes.sublist(0, 4), ascii.encode('UCPF')) ||
        bytes[4] != 1 ||
        bytes[5] != 1 ||
        data.getUint16(6) != headerBytes ||
        data.getUint32(8) != chunkBytes ||
        data.getUint32(24) != keyId) {
      throw const PrivateFileException(
        AppErrorCode.privateFileFormatUnsupported,
      );
    }
    if (data.getUint64(12) != binding.logicalLength ||
        data.getUint32(20) != _count(binding.logicalLength) ||
        bytes.sublist(52).any((value) => value != 0)) {
      throw const PrivateFileException(
        AppErrorCode.privateFileAuthenticationFailed,
      );
    }
  }

  static Uint8List _prefix(int index, int size, bool terminal) {
    final bytes = Uint8List(16);
    final data = ByteData.sublistView(bytes);
    bytes[0] = terminal ? 1 : 0;
    bytes[1] = 1;
    data.setUint16(2, 16);
    data.setUint32(4, index);
    data.setUint32(8, size);
    data.setUint32(12, size + 16);
    return bytes;
  }

  static Uint8List _nonce(Uint8List header, int index) {
    final result = Uint8List(12)..setRange(0, 8, header, 44);
    ByteData.sublistView(result).setUint32(8, index);
    return result;
  }

  static Uint8List _aad(
    PrivateFileBinding binding,
    Uint8List header,
    Uint8List prefix, [
    int keyId = 1,
  ]) {
    final output = BytesBuilder(copy: false);
    for (final bytes in [
      utf8.encode('unboundchat-private-file-record:v1'),
      PrivateFileKeys.context(binding, keyId: keyId),
      header,
    ]) {
      final size = Uint8List(4);
      ByteData.sublistView(size).setUint32(0, bytes.length);
      output
        ..add(size)
        ..add(bytes);
    }
    output.add(prefix);
    return output.takeBytes();
  }
}

bool _same(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  var mismatch = 0;
  for (var i = 0; i < left.length; i++) {
    mismatch |= left[i] ^ right[i];
  }
  return mismatch == 0;
}

final class _Digest implements Sink<crypto.Digest> {
  _Digest() {
    _sink = crypto.sha256.startChunkedConversion(this);
  }
  late final ByteConversionSink _sink;
  crypto.Digest? _value;
  void addBytes(List<int> bytes) => _sink.add(bytes);
  @override
  void add(crypto.Digest value) {
    _value = value;
  }

  @override
  void close() {}
  crypto.Digest finish() {
    if (_value == null) _sink.close();
    return _value!;
  }
}
