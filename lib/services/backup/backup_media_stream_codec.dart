// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:uuid/uuid.dart';

import '../../features/hermes/hermes_media.dart';
import 'backup_encryption_service.dart';
import 'backup_blob.dart';

const _mediaChunk = 256 * 1024;

final class _HashSink implements Sink<crypto.Digest> {
  crypto.Digest? value;
  @override
  void add(crypto.Digest data) {
    value = data;
  }

  @override
  void close() {}
}

final class _MediaBytes {
  _MediaBytes(Stream<List<int>> input) : _iterator = StreamIterator(input);
  final StreamIterator<List<int>> _iterator;
  List<int> _chunk = const [];
  int _offset = 0;
  bool _cancelled = false;
  Future<void>? _cancellation;
  Future<void> cancel() {
    _cancelled = true;
    return _cancellation ??= _iterator.cancel();
  }

  Future<Uint8List?> read(int length, {bool allowEof = false}) async {
    final result = Uint8List(length);
    var position = 0;
    while (position < length) {
      if (_cancelled) throw StateError('Media stream cancelled');
      if (_offset == _chunk.length) {
        if (!await _iterator.moveNext()) {
          if (position == 0 && allowEof) return null;
          throw const FormatException('Truncated media stream');
        }
        _chunk = _iterator.current;
        _offset = 0;
        if (_chunk.length > _mediaChunk) {
          throw const FormatException('Unbounded media stream chunk');
        }
        if (_chunk.isEmpty) continue;
      }
      final count = min(length - position, _chunk.length - _offset);
      result.setRange(position, position + count, _chunk, _offset);
      position += count;
      _offset += count;
    }
    return result;
  }
}

final class _PortableMediaRecords {
  static final _aes = AesGcm.with256bits();
  static Uint8List _lengthPrefix(List<int> bytes) {
    final result = Uint8List(4 + bytes.length);
    ByteData.sublistView(result).setUint32(0, bytes.length);
    result.setRange(4, result.length, bytes);
    return result;
  }

  static Uint8List _prefix(int index, int size, bool finalRecord) {
    final result = Uint8List(16);
    final data = ByteData.sublistView(result);
    result[0] = finalRecord ? 1 : 0;
    result[1] = 1;
    data.setUint16(2, 16);
    data.setUint32(4, index);
    data.setUint32(8, size);
    data.setUint32(12, size + 16);
    return result;
  }

  static Uint8List _nonce(Uint8List header, int index) {
    final bytes = Uint8List(12)..setRange(0, 8, header, 44);
    ByteData.sublistView(bytes).setUint32(8, index);
    return bytes;
  }

  static Uint8List _header(HermesStoredMedia asset, String magic) {
    final size = asset.size!;
    final count = (size + _mediaChunk - 1) ~/ _mediaChunk;
    final header = Uint8List(64);
    final h = ByteData.sublistView(header);
    header.setRange(0, 4, ascii.encode(magic));
    header[4] = 1;
    header[5] = 1;
    h.setUint16(6, 64);
    h.setUint32(8, _mediaChunk);
    h.setUint64(12, size);
    h.setUint32(20, count);
    h.setUint32(24, 1);
    final attempt = const Uuid().v4().replaceAll('-', '');
    header.setRange(28, 44, [
      for (var i = 0; i < 32; i += 2)
        int.parse(attempt.substring(i, i + 2), radix: 16),
    ]);
    final random = Random.secure();
    header.setRange(44, 52, List.generate(8, (_) => random.nextInt(256)));
    return header;
  }
}

/// Portable ciphertext uses only the current backup's random outer key.
/// Callers retain their local lease until this awaited operation completes.
final class BackupMediaStreamCodec {
  const BackupMediaStreamCodec();

  Uint8List _context(
    HermesStoredMedia asset,
    Uint8List header,
  ) => Uint8List.fromList([
    ..._PortableMediaRecords._lengthPrefix(
      utf8.encode('unboundchat-hermes-portable-media:v1'),
    ),
    ..._PortableMediaRecords._lengthPrefix(utf8.encode(asset.version.assetId)),
    ..._PortableMediaRecords._lengthPrefix(
      utf8.encode('${asset.version.generation}'),
    ),
    ..._PortableMediaRecords._lengthPrefix(utf8.encode(asset.direction.name)),
    ...header.sublist(28, 44),
  ]);

  Uint8List _aad(Uint8List context, Uint8List header, Uint8List prefix) =>
      Uint8List.fromList([
        ..._PortableMediaRecords._lengthPrefix(
          utf8.encode('unboundchat-hermes-portable-record:v1'),
        ),
        ..._PortableMediaRecords._lengthPrefix(context),
        ..._PortableMediaRecords._lengthPrefix(header),
        ...prefix,
      ]);

  void _validate(HermesStoredMedia asset) {
    HermesMediaStoreIntent(
      version: asset.version,
      direction: asset.direction,
      kind: asset.kind,
      mimeType: asset.mimeType,
      displayName: asset.displayName,
      size: asset.size ?? 0,
      expectedSha256: asset.sha256,
    ).validate();
    if (asset.state != HermesMediaAssetState.ready || asset.sha256 == null) {
      throw const FormatException('Portable media requires verified metadata');
    }
  }

  /// Produces bounded ciphertext; neither device identity nor its key is copied.
  Future<BackupBlob> encode({
    required BackupDataKeyScope keys,
    required HermesStoredMedia asset,
    required HermesMediaReadLease lease,
    required int maximumBytes,
    required File target,
    required void Function() check,
  }) async {
    _validate(asset);
    final size = asset.size!;
    final count = (size + _mediaChunk - 1) ~/ _mediaChunk;
    final encodedSize = size + count * 32 + 128;
    if (encodedSize > maximumBytes ||
        lease.version != asset.version ||
        lease.size != size ||
        lease.sha256 != asset.sha256) {
      throw const FormatException(
        'Portable media capture does not match budget or identity',
      );
    }
    final header = _PortableMediaRecords._header(asset, 'UHMB');
    final context = _context(asset, header);
    await target.parent.create(recursive: true);
    final output = await target.open(mode: FileMode.write);
    var complete = false;
    BackupBuffers.acquire(4 * _mediaChunk);
    try {
      await output.writeFrom(header);
      await keys.withDerivedKey(
        info: context,
        use: (key) async {
          final input = _MediaBytes(lease.plaintext);
          final sink = _HashSink();
          final hash = crypto.sha256.startChunkedConversion(sink);
          try {
            for (var index = 0; index <= count; index++) {
              check();
              final finalRecord = index == count;
              late Uint8List plain;
              if (finalRecord) {
                if (await input.read(1, allowEof: true) != null) {
                  throw const FormatException('Portable media length mismatch');
                }
                hash.close();
                if (sink.value.toString() != asset.sha256) {
                  throw const FormatException('Portable media digest mismatch');
                }
                plain = Uint8List.fromList(sink.value!.bytes);
              } else {
                plain = (await input.read(
                  min(_mediaChunk, size - index * _mediaChunk),
                ))!;
                hash.add(plain);
              }
              try {
                final prefix = _PortableMediaRecords._prefix(
                  index,
                  plain.length,
                  finalRecord,
                );
                final sealed = await _PortableMediaRecords._aes.encrypt(
                  plain,
                  secretKey: key,
                  nonce: _PortableMediaRecords._nonce(header, index),
                  aad: _aad(context, header, prefix),
                );
                check();
                await output.writeFrom(prefix);
                await output.writeFrom(sealed.cipherText);
                await output.writeFrom(sealed.mac.bytes);
              } finally {
                plain.fillRange(0, plain.length, 0);
              }
            }
          } finally {
            await input.cancel();
          }
        },
      );
      if (await output.length() != encodedSize) {
        throw StateError('Portable media size mismatch');
      }
      await output.flush();
      check();
      complete = true;
    } finally {
      BackupBuffers.release(4 * _mediaChunk);
      await output.close();
      if (!complete && await target.exists()) await target.delete();
    }
    return BackupBlob.inspect(target);
  }

  /// The consumer must finish local encrypted staging before this scope closes.
  Future<void> decodeInto({
    required BackupDataKeyScope keys,
    required HermesStoredMedia asset,
    required BackupBlob ciphertext,
    required void Function() check,
    required Future<void> Function(Stream<List<int>> plaintext) consume,
  }) async {
    _validate(asset);
    final size = asset.size!;
    final count = (size + _mediaChunk - 1) ~/ _mediaChunk;
    if (ciphertext.length != size + count * 32 + 128) {
      throw const FormatException('Invalid portable media length');
    }
    final input = await ciphertext.file.open();
    BackupBuffers.acquire(4 * _mediaChunk);
    try {
      Future<Uint8List> read(int length) async {
        check();
        final bytes = await input.read(length);
        if (bytes.length != length) {
          throw const FormatException('Truncated portable media');
        }
        return bytes;
      }

      final header = await read(64);
      final h = ByteData.sublistView(header);
      if (ascii.decode(header.sublist(0, 4), allowInvalid: true) != 'UHMB' ||
          header[4] != 1 ||
          header[5] != 1 ||
          h.getUint16(6) != 64 ||
          h.getUint32(8) != _mediaChunk ||
          h.getUint64(12) != size ||
          h.getUint32(20) != count ||
          h.getUint32(24) != 1 ||
          header.sublist(52).any((byte) => byte != 0)) {
        throw const FormatException('Invalid portable media envelope');
      }
      final context = _context(asset, header);
      await keys.withDerivedKey(
        info: context,
        use: (key) async {
          var completed = false;
          var accepting = true;
          Stream<List<int>> plaintext() async* {
            final sink = _HashSink();
            final hash = crypto.sha256.startChunkedConversion(sink);
            var offset = 64;
            for (var index = 0; index <= count; index++) {
              if (!accepting) {
                throw StateError('Portable media consumer is closed');
              }
              final finalRecord = index == count;
              final length = finalRecord
                  ? 32
                  : min(_mediaChunk, size - index * _mediaChunk);
              final prefix = await read(16);
              offset += 16;
              if (base64Encode(prefix) !=
                  base64Encode(
                    _PortableMediaRecords._prefix(index, length, finalRecord),
                  )) {
                throw const FormatException(
                  'Portable media record order mismatch',
                );
              }
              final plain = await _PortableMediaRecords._aes.decrypt(
                SecretBox(
                  await read(length),
                  nonce: _PortableMediaRecords._nonce(header, index),
                  mac: Mac(await read(16)),
                ),
                secretKey: key,
                aad: _aad(context, header, prefix),
              );
              offset += length + 16;
              if (!accepting) {
                throw StateError('Portable media consumer is closed');
              }
              if (finalRecord) {
                hash.close();
                if (base64Encode(plain) != base64Encode(sink.value!.bytes) ||
                    sink.value.toString() != asset.sha256 ||
                    offset != ciphertext.length) {
                  throw const FormatException(
                    'Portable media final integrity mismatch',
                  );
                }
                completed = true;
              } else {
                hash.add(plain);
                yield plain;
              }
            }
          }

          try {
            await consume(plaintext());
            if (!completed) {
              throw const FormatException(
                'Portable media consumer stopped early',
              );
            }
          } on SecretBoxAuthenticationError {
            throw const FormatException('Portable media authentication failed');
          } finally {
            accepting = false;
          }
        },
      );
    } finally {
      BackupBuffers.release(4 * _mediaChunk);
      await input.close();
    }
  }
}
