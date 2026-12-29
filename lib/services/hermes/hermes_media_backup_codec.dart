// SPDX-License-Identifier: MIT
part of 'hermes_media_vault.dart';

const _mediaChunk = 256 * 1024;

/// Test-only observer handed each scoped media key's bytes as it is created,
/// so tests can prove the bytes are zeroed once the key is destroyed.
/// Production leaves it null.
void Function(Uint8List scopedKey)? hermesMediaScopedKeyObserverForTesting;

final class _EnvelopeProof {
  const _EnvelopeProof(this.sha256, this.ciphertextSize, this.ciphertextSha256);
  final String sha256;
  final int ciphertextSize;
  final String ciphertextSha256;
  HermesStoredMedia apply(HermesStoredMedia asset) => HermesStoredMedia(
    version: asset.version,
    direction: asset.direction,
    kind: asset.kind,
    mimeType: asset.mimeType,
    displayName: asset.displayName,
    state: HermesMediaAssetState.ready,
    size: asset.size,
    sha256: sha256,
    ciphertextSize: ciphertextSize,
    ciphertextSha256: ciphertextSha256,
  );
}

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

final class _MediaEnvelope {
  static final _aes = AesGcm.with256bits();
  static final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);

  static Uint8List _lengthPrefix(List<int> bytes) {
    final result = Uint8List(4 + bytes.length);
    ByteData.sublistView(result).setUint32(0, bytes.length);
    result.setRange(4, result.length, bytes);
    return result;
  }

  static Uint8List _context(
    LocalDataIdentity identity,
    HermesStoredMedia asset,
    Uint8List header,
  ) => _contextBytes(
    _mediaNamespace(identity),
    asset.version.assetId,
    asset.version.generation,
    asset.direction.name,
    header,
  );

  /// The same binding, expressed in values a worker isolate can be given
  /// without handing it the account identity object or the raw account id.
  static Uint8List _contextBytes(
    String namespace,
    String assetId,
    int generation,
    String direction,
    Uint8List header,
  ) => Uint8List.fromList([
    ..._lengthPrefix(utf8.encode('unboundchat-hermes-local-media:v1')),
    ..._lengthPrefix(utf8.encode(namespace)),
    ..._lengthPrefix(utf8.encode(assetId)),
    ..._lengthPrefix(utf8.encode('$generation')),
    ..._lengthPrefix(utf8.encode(direction)),
    ...header.sublist(28, 44),
  ]);

  /// Decodes the stored root key. The caller owns zeroing the result.
  static Uint8List _keyBytes(String hex) => Uint8List.fromList([
    for (var i = 0; i < hex.length; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ]);

  /// Derives the per-asset key into bytes this codec zeroes on destroy.
  ///
  /// `Hkdf.deriveKey` returns `SecretKeyData(result)` without
  /// `overwriteWhenDestroyed`, so destroying it only drops the reference and
  /// never zeroes the key. The bytes are copied into a key that overwrites on
  /// destroy and the library's instance is released at once.
  static Future<SecretKeyData> _scopedKey(
    SecretKey root,
    Uint8List context,
  ) async {
    final derived = await _hkdf.deriveKey(
      secretKey: root,
      nonce: crypto.sha256.convert(context).bytes,
      info: utf8.encode('unboundchat-hermes-local-asset-key:v1'),
    );
    try {
      final bytes = Uint8List.fromList(derived.bytes);
      hermesMediaScopedKeyObserverForTesting?.call(bytes);
      return SecretKeyData(bytes, overwriteWhenDestroyed: true);
    } finally {
      derived.destroy();
    }
  }

  static Future<T> _withKey<T>(
    LocalDataIdentity identity,
    Uint8List context,
    Future<T> Function(SecretKey) use,
  ) async {
    final rootText = await DatabaseEncryptionManager.instance.readKey(identity);
    if (rootText == null) throw StateError('Media encryption key unavailable');
    final bytes = _keyBytes(rootText);
    final root = SecretKeyData(bytes, overwriteWhenDestroyed: true);
    SecretKey? key;
    try {
      key = await _scopedKey(root, context);
      return await use(key);
    } finally {
      key?.destroy();
      root.destroy();
      bytes.fillRange(0, bytes.length, 0);
    }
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

  static Uint8List _aad(
    Uint8List context,
    Uint8List header,
    Uint8List prefix,
  ) => Uint8List.fromList([
    ..._lengthPrefix(utf8.encode('unboundchat-hermes-local-record:v1')),
    ..._lengthPrefix(context),
    ..._lengthPrefix(header),
    ...prefix,
  ]);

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

  static Future<_EnvelopeProof> encode(
    File file,
    HermesStoredMedia asset,
    LocalDataIdentity identity,
    Stream<List<int>> source,
    _VaultWork work,
  ) async {
    final size = asset.size!;
    final count = (size + _mediaChunk - 1) ~/ _mediaChunk;
    final header = _header(asset, 'UHML');
    final context = _context(identity, asset, header);
    return _withKey(identity, context, (key) async {
      work.vault._check(work);
      if (await file.exists()) throw StateError('Media partial already exists');
      final output = await file.open(mode: FileMode.write);
      work.ioSettled = false;
      final input = _MediaBytes(source);
      work.cancelStream = input.cancel;
      final plainSink = _HashSink();
      final plainHash = crypto.sha256.startChunkedConversion(plainSink);
      final cipherSink = _HashSink();
      final cipherHash = crypto.sha256.startChunkedConversion(cipherSink);
      var cipherSize = 0;
      Future<void> append(List<int> bytes) async {
        await output.writeFrom(bytes);
        cipherHash.add(bytes);
        cipherSize += bytes.length;
      }

      try {
        await append(header);
        for (var index = 0; index <= count; index++) {
          work.vault._check(work);
          final finalRecord = index == count;
          final length = finalRecord
              ? 32
              : min(_mediaChunk, size - index * _mediaChunk);
          late Uint8List plain;
          if (finalRecord) {
            if (await input.read(1, allowEof: true) != null) {
              throw const FormatException('Media length mismatch');
            }
            plainHash.close();
            if (asset.sha256 != null &&
                plainSink.value.toString() != asset.sha256) {
              throw const FormatException('Media digest mismatch');
            }
            plain = Uint8List.fromList(plainSink.value!.bytes);
          } else {
            plain = (await input.read(length))!;
            plainHash.add(plain);
          }
          try {
            final prefix = _prefix(index, length, finalRecord);
            final sealed = await _aes.encrypt(
              plain,
              secretKey: key,
              nonce: _nonce(header, index),
              aad: _aad(context, header, prefix),
            );
            await append(prefix);
            await append(sealed.cipherText);
            await append(sealed.mac.bytes);
          } finally {
            plain.fillRange(0, plain.length, 0);
          }
        }
        await output.flush();
        cipherHash.close();
        return _EnvelopeProof(
          plainSink.value.toString(),
          cipherSize,
          cipherSink.value.toString(),
        );
      } finally {
        try {
          await input.cancel();
        } finally {
          await output.close();
        }
        work.cancelStream = null;
        work.ioSettled = true;
      }
    });
  }

  static Stream<List<int>> decode(
    File file,
    HermesStoredMedia asset,
    LocalDataIdentity identity,
    _VaultWork work,
  ) async* {
    final input = _MediaBytes(file.openRead());
    work.cancelStream = input.cancel;
    work.ioSettled = false;
    try {
      final header = (await input.read(64))!;
      final h = ByteData.sublistView(header);
      final size = asset.size!;
      final count = (size + _mediaChunk - 1) ~/ _mediaChunk;
      if (ascii.decode(header.sublist(0, 4), allowInvalid: true) != 'UHML' ||
          header[4] != 1 ||
          header[5] != 1 ||
          h.getUint16(6) != 64 ||
          h.getUint32(8) != _mediaChunk ||
          h.getUint64(12) != size ||
          h.getUint32(20) != count ||
          h.getUint32(24) != 1 ||
          header.sublist(52).any((b) => b != 0)) {
        throw const FormatException('Invalid media envelope');
      }
      final context = _context(identity, asset, header);
      // The key is never returned through the stream or a feature-facing port.
      final rootText = await DatabaseEncryptionManager.instance.readKey(
        identity,
      );
      if (rootText == null) {
        throw StateError('Media encryption key unavailable');
      }
      final bytes = _keyBytes(rootText);
      final root = SecretKeyData(bytes, overwriteWhenDestroyed: true);
      SecretKey? key;
      try {
        key = await _scopedKey(root, context);
        final sink = _HashSink();
        final hash = crypto.sha256.startChunkedConversion(sink);
        for (var index = 0; index <= count; index++) {
          work.vault._check(work);
          final finalRecord = index == count;
          final length = finalRecord
              ? 32
              : min(_mediaChunk, size - index * _mediaChunk);
          final prefix = (await input.read(16))!;
          if (base64Encode(prefix) !=
              base64Encode(_prefix(index, length, finalRecord))) {
            throw const FormatException('Media record order mismatch');
          }
          final ciphertext = (await input.read(length))!;
          final tag = (await input.read(16))!;
          final plain = await _aes.decrypt(
            SecretBox(ciphertext, nonce: _nonce(header, index), mac: Mac(tag)),
            secretKey: key,
            aad: _aad(context, header, prefix),
          );
          if (finalRecord) {
            hash.close();
            if (base64Encode(plain) != base64Encode(sink.value!.bytes) ||
                (asset.sha256 != null &&
                    asset.sha256 != sink.value.toString()) ||
                await input.read(1, allowEof: true) != null) {
              throw const FormatException('Media final integrity mismatch');
            }
          } else {
            hash.add(plain);
            yield plain;
          }
        }
      } finally {
        key?.destroy();
        root.destroy();
        bytes.fillRange(0, bytes.length, 0);
      }
    } on SecretBoxAuthenticationError {
      throw const FormatException('Media authentication failed');
    } finally {
      await input.cancel();
      work.cancelStream = null;
      work.ioSettled = true;
    }
  }

  static Future<_EnvelopeProof> verify(
    File file,
    HermesStoredMedia asset,
    LocalDataIdentity identity,
    _VaultWork work,
  ) async {
    final sink = _HashSink();
    final hash = crypto.sha256.startChunkedConversion(sink);
    await for (final bytes in decode(file, asset, identity, work)) {
      hash.add(bytes);
    }
    hash.close();
    final cipherSink = _HashSink();
    final cipherHash = crypto.sha256.startChunkedConversion(cipherSink);
    var size = 0;
    final input = _MediaBytes(file.openRead());
    work.cancelStream = input.cancel;
    work.ioSettled = false;
    try {
      final expected =
          asset.size! +
          32 * ((asset.size! + _mediaChunk - 1) ~/ _mediaChunk) +
          128;
      while (size < expected) {
        work.vault._check(work);
        final bytes = (await input.read(min(_mediaChunk, expected - size)))!;
        cipherHash.add(bytes);
        size += bytes.length;
      }
      if (await input.read(1, allowEof: true) != null) {
        throw const FormatException('Unexpected media trailing bytes');
      }
    } finally {
      await input.cancel();
      work.cancelStream = null;
      work.ioSettled = true;
    }
    cipherHash.close();
    return _EnvelopeProof(
      sink.value.toString(),
      size,
      cipherSink.value.toString(),
    );
  }
}

final class _MediaWrite implements HermesMediaWriteOperation {
  _MediaWrite(this.vault, this.work, this.intent) {
    work.stop = requestCancel;
  }
  final HermesMediaVault vault;
  final _VaultWork work;
  final HermesMediaStoreIntent intent;
  final Completer<void> _settled = Completer<void>();
  bool _started = false;
  Object? _cancelFailure;
  StackTrace? _cancelStack;
  Future<void>? _closing;
  @override
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    requestCancel();
    await settled;
    await work.release();
    final failure = _cancelFailure;
    if (failure != null) Error.throwWithStackTrace(failure, _cancelStack!);
  }

  @override
  Future<void> get settled => _settled.future;
  @override
  void requestCancel() {
    work.cancelled = true;
    work.cancelStreamNow();
    if (!_started) {
      _started = true;
      unawaited(_cancelBeforeStart());
    }
  }

  Future<void> _cancelBeforeStart() async {
    try {
      await vault._storage.invalidate(
        intent.version,
        HermesMediaReasonCode.cancelled,
      );
    } catch (error, stack) {
      // close() reports this failure after releasing the settled I/O hold.
      _cancelFailure = error;
      _cancelStack = stack;
    } finally {
      _settled.complete();
    }
  }

  @override
  Future<HermesStoredMedia> write(Stream<List<int>> plaintext) async {
    if (_started) throw StateError('Media write source already assigned');
    _started = true;
    final asset = HermesStoredMedia(
      version: intent.version,
      direction: intent.direction,
      kind: intent.kind,
      mimeType: intent.mimeType,
      displayName: intent.displayName,
      state: HermesMediaAssetState.staging,
      size: intent.size,
      sha256: intent.expectedSha256,
      ciphertextSize: null,
      ciphertextSha256: null,
    );
    try {
      vault._check(work);
      final partial = await work.owner!.file('${intent.version.assetId}.part');
      final finalFile = await work.owner!.file('${intent.version.assetId}.uhm');
      if (await finalFile.exists()) {
        throw StateError('Media final file already exists');
      }
      final proof = await _MediaEnvelope.encode(
        partial,
        asset,
        vault.identity,
        plaintext,
        work,
      );
      final ready = proof.apply(asset);
      await vault._verify(partial, ready, work);
      vault._check(work);
      await partial.rename(finalFile.path);
      vault._check(work);
      if (!await vault._storage.publish(ready)) {
        throw StateError('Media publication identity changed');
      }
      vault._check(work);
      return ready;
    } catch (error) {
      await vault._storage.invalidate(
        intent.version,
        work.cancelled
            ? HermesMediaReasonCode.cancelled
            : error is FormatException
            ? HermesMediaReasonCode.integrity
            : HermesMediaReasonCode.unavailable,
      );
      rethrow;
    } finally {
      if (work.ioSettled && !_settled.isCompleted) _settled.complete();
    }
  }
}

final class _MediaRead implements HermesMediaReadLease {
  _MediaRead(this.vault, this.work, this.asset, this.file) {
    work.stop = requestCancel;
  }
  final HermesMediaVault vault;
  final _VaultWork work;
  final HermesStoredMedia asset;
  final File file;
  final Completer<void> _settled = Completer<void>();
  bool _started = false;
  Future<void>? _closing;
  @override
  HermesMediaAssetVersion get version => asset.version;
  @override
  int get size => asset.size!;
  @override
  String get sha256 => asset.sha256!;
  @override
  Future<void> get settled => _settled.future;
  @override
  late final Stream<List<int>> plaintext = _stream();
  Stream<List<int>> _stream() async* {
    if (_started) throw StateError('Media read already started');
    _started = true;
    try {
      vault._check(work);
      yield* _MediaEnvelope.decode(file, asset, vault.identity, work);
    } finally {
      if (work.ioSettled && !_settled.isCompleted) _settled.complete();
    }
  }

  @override
  void requestCancel() {
    work.cancelled = true;
    work.cancelStreamNow();
    if (!_started && !_settled.isCompleted) _settled.complete();
  }

  @override
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    requestCancel();
    await settled;
    await work.release();
  }
}

/// Portable ciphertext uses only the current backup's random outer key.
/// Callers retain their local lease until this awaited operation completes.
final class HermesMediaBackupCodec {
  const HermesMediaBackupCodec();

  Uint8List _context(HermesStoredMedia asset, Uint8List header) =>
      Uint8List.fromList([
        ..._MediaEnvelope._lengthPrefix(
          utf8.encode('unboundchat-hermes-portable-media:v1'),
        ),
        ..._MediaEnvelope._lengthPrefix(utf8.encode(asset.version.assetId)),
        ..._MediaEnvelope._lengthPrefix(
          utf8.encode('${asset.version.generation}'),
        ),
        ..._MediaEnvelope._lengthPrefix(utf8.encode(asset.direction.name)),
        ...header.sublist(28, 44),
      ]);

  Uint8List _aad(Uint8List context, Uint8List header, Uint8List prefix) =>
      Uint8List.fromList([
        ..._MediaEnvelope._lengthPrefix(
          utf8.encode('unboundchat-hermes-portable-record:v1'),
        ),
        ..._MediaEnvelope._lengthPrefix(context),
        ..._MediaEnvelope._lengthPrefix(header),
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
  Future<Uint8List> encode({
    required BackupDataKeyScope keys,
    required HermesStoredMedia asset,
    required HermesMediaReadLease lease,
    required int maximumBytes,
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
    final header = _MediaEnvelope._header(asset, 'UHMB');
    final context = _context(asset, header);
    final output = BytesBuilder(copy: false)..add(header);
    await keys.withDerivedKey(
      info: context,
      use: (key) async {
        final input = _MediaBytes(lease.plaintext);
        final sink = _HashSink();
        final hash = crypto.sha256.startChunkedConversion(sink);
        try {
          for (var index = 0; index <= count; index++) {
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
              final prefix = _MediaEnvelope._prefix(
                index,
                plain.length,
                finalRecord,
              );
              final sealed = await _MediaEnvelope._aes.encrypt(
                plain,
                secretKey: key,
                nonce: _MediaEnvelope._nonce(header, index),
                aad: _aad(context, header, prefix),
              );
              output
                ..add(prefix)
                ..add(sealed.cipherText)
                ..add(sealed.mac.bytes);
            } finally {
              plain.fillRange(0, plain.length, 0);
            }
          }
        } finally {
          await input.cancel();
        }
      },
    );
    if (output.length != encodedSize) {
      throw StateError('Portable media size mismatch');
    }
    return output.takeBytes();
  }

  /// The consumer must finish local encrypted staging before this scope closes.
  Future<void> decodeInto({
    required BackupDataKeyScope keys,
    required HermesStoredMedia asset,
    required Uint8List ciphertext,
    required Future<void> Function(Stream<List<int>> plaintext) consume,
  }) async {
    _validate(asset);
    final size = asset.size!;
    final count = (size + _mediaChunk - 1) ~/ _mediaChunk;
    if (ciphertext.length != size + count * 32 + 128) {
      throw const FormatException('Invalid portable media length');
    }
    final header = Uint8List.fromList(ciphertext.sublist(0, 64));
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
            final prefix = Uint8List.sublistView(
              ciphertext,
              offset,
              offset + 16,
            );
            offset += 16;
            if (base64Encode(prefix) !=
                base64Encode(
                  _MediaEnvelope._prefix(index, length, finalRecord),
                )) {
              throw const FormatException(
                'Portable media record order mismatch',
              );
            }
            final plain = await _MediaEnvelope._aes.decrypt(
              SecretBox(
                Uint8List.sublistView(ciphertext, offset, offset + length),
                nonce: _MediaEnvelope._nonce(header, index),
                mac: Mac(
                  Uint8List.sublistView(
                    ciphertext,
                    offset + length,
                    offset + length + 16,
                  ),
                ),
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
  }
}
