// SPDX-License-Identifier: MIT
part of 'hermes_media_vault.dart';

/// Exactly the facts one bounded decrypt needs, in sendable form.
///
/// The account identity object and the raw account id stay on the calling
/// isolate; only the derived namespace crosses. [rootKey] is the one piece of
/// key material that crosses, it crosses as bytes for the duration of a single
/// call, and both sides zero their copy before that call returns.
final class _MediaDecodeRequest {
  _MediaDecodeRequest({
    required this.path,
    required this.namespace,
    required this.assetId,
    required this.generation,
    required this.direction,
    required this.size,
    required this.sha256,
    required this.ciphertextSize,
    required this.ciphertextSha256,
    required this.rootKey,
  });

  final String path;
  final String namespace;
  final String assetId;
  final int generation;
  final String direction;
  final int size;
  final String? sha256;
  final int? ciphertextSize;
  final String? ciphertextSha256;
  final Uint8List rootKey;
}

/// Reads one whole asset off the calling isolate, verified exactly as strictly
/// as [HermesMediaVault.openVerifiedRead].
///
/// The root key is read here because the platform credential store is only
/// reachable from the root isolate; derivation and every cipher operation run
/// inside the worker. The plaintext comes back as external memory so the
/// caller-side peak stays at one copy of it.
Future<Uint8List> _readVerifiedMediaBytes(
  File file,
  HermesStoredMedia asset,
  LocalDataIdentity identity,
  _VaultWork work,
) async {
  final size = asset.size!;
  if (size < 1 || size > hermesMediaMaximumBytes) {
    throw const FormatException('Media read is not bounded');
  }
  final rootText = await DatabaseEncryptionManager.instance.readKey(identity);
  if (rootText == null) throw StateError('Media encryption key unavailable');
  final rootKey = _MediaEnvelope._keyBytes(rootText);
  final request = _MediaDecodeRequest(
    path: file.path,
    namespace: _mediaNamespace(identity),
    assetId: asset.version.assetId,
    generation: asset.version.generation,
    direction: asset.direction.name,
    size: size,
    sha256: asset.sha256,
    ciphertextSize: asset.ciphertextSize,
    ciphertextSha256: asset.ciphertextSha256,
    rootKey: rootKey,
  );
  // The worker owns the file handle and always runs to completion, so the read
  // is settled I/O for exactly the span of the dispatched call.
  work.ioSettled = false;
  try {
    work.vault._check(work);
    final transferred = await runHermesMediaCipher(
      () => _decodeMediaAsset(request),
    );
    return transferred.materialize().asUint8List();
  } finally {
    rootKey.fillRange(0, rootKey.length, 0);
    work.ioSettled = true;
  }
}

/// Decrypts and verifies one stored envelope in a single pass over the file.
///
/// Runs on the worker isolate: it opens the ciphertext itself, derives the
/// asset key from [_MediaDecodeRequest.rootKey], and returns the plaintext as
/// transferable external memory. Every failure is reported as the same
/// `FormatException`/`StateError` shape the streaming decoder uses, so nothing
/// that cannot cross an isolate boundary escapes.
Future<TransferableTypedData> _decodeMediaAsset(
  _MediaDecodeRequest request,
) async {
  final size = request.size;
  final count = (size + _mediaChunk - 1) ~/ _mediaChunk;
  final plaintext = Uint8List(size);
  final input = _MediaBytes(File(request.path).openRead());
  final cipherSink = _HashSink();
  final cipherHash = crypto.sha256.startChunkedConversion(cipherSink);
  var cipherSize = 0;
  Uint8List reading(Uint8List bytes) {
    cipherHash.add(bytes);
    cipherSize += bytes.length;
    return bytes;
  }

  SecretKeyData? root;
  SecretKey? key;
  try {
    final header = reading((await input.read(64))!);
    final h = ByteData.sublistView(header);
    if (ascii.decode(header.sublist(0, 4), allowInvalid: true) != 'UHML' ||
        header[4] != 1 ||
        header[5] != 1 ||
        h.getUint16(6) != 64 ||
        h.getUint32(8) != _mediaChunk ||
        h.getUint64(12) != size ||
        h.getUint32(20) != count ||
        h.getUint32(24) != 1 ||
        header.sublist(52).any((byte) => byte != 0)) {
      throw const FormatException('Invalid media envelope');
    }
    final context = _MediaEnvelope._contextBytes(
      request.namespace,
      request.assetId,
      request.generation,
      request.direction,
      header,
    );
    root = SecretKeyData(request.rootKey, overwriteWhenDestroyed: true);
    key = await _MediaEnvelope._scopedKey(root, context);
    final sink = _HashSink();
    final hash = crypto.sha256.startChunkedConversion(sink);
    var offset = 0;
    for (var index = 0; index <= count; index++) {
      final finalRecord = index == count;
      final length = finalRecord
          ? 32
          : min(_mediaChunk, size - index * _mediaChunk);
      final prefix = reading((await input.read(16))!);
      if (base64Encode(prefix) !=
          base64Encode(_MediaEnvelope._prefix(index, length, finalRecord))) {
        throw const FormatException('Media record order mismatch');
      }
      final ciphertext = reading((await input.read(length))!);
      final tag = reading((await input.read(16))!);
      final plain = await _MediaEnvelope._aes.decrypt(
        SecretBox(
          ciphertext,
          nonce: _MediaEnvelope._nonce(header, index),
          mac: Mac(tag),
        ),
        secretKey: key,
        aad: _MediaEnvelope._aad(context, header, prefix),
      );
      if (finalRecord) {
        hash.close();
        if (base64Encode(plain) != base64Encode(sink.value!.bytes) ||
            (request.sha256 != null &&
                request.sha256 != sink.value.toString()) ||
            await input.read(1, allowEof: true) != null) {
          throw const FormatException('Media final integrity mismatch');
        }
      } else {
        hash.add(plain);
        plaintext.setRange(offset, offset + plain.length, plain);
        offset += plain.length;
      }
    }
    cipherHash.close();
    if (offset != size ||
        (request.ciphertextSize != null &&
            request.ciphertextSize != cipherSize) ||
        (request.ciphertextSha256 != null &&
            request.ciphertextSha256 != cipherSink.value.toString())) {
      throw const FormatException('Media integrity verification failed');
    }
    return TransferableTypedData.fromList([plaintext]);
  } on SecretBoxAuthenticationError {
    plaintext.fillRange(0, plaintext.length, 0);
    throw const FormatException('Media authentication failed');
  } catch (error) {
    // A rejected read must not leave decrypted records behind for the worker's
    // remaining lifetime; the caller still sees the original failure.
    plaintext.fillRange(0, plaintext.length, 0);
    rethrow;
  } finally {
    key?.destroy();
    root?.destroy();
    request.rootKey.fillRange(0, request.rootKey.length, 0);
    await input.cancel();
  }
}
