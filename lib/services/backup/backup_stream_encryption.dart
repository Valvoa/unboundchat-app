// SPDX-License-Identifier: MIT
part of 'backup_encryption_service.dart';

const _archiveChunkBytes = 64 * 1024;
const _maximumEnvelopeBytes = 0xfffffffe;

extension BackupStreamEncryption on BackupEncryptionService {
  /// v4 authenticates ordered 64 KiB records and an explicit final byte count.
  /// The GCM library's whole-message stream API buffers, so records deliberately
  /// use its ordinary, authenticated one-shot operation with a fixed bound.
  Future<File> createWrappedEncryptedBackupFileScoped({
    required BackupEncryptionKeyMaterial keyMaterial,
    required File target,
    required Future<File> Function(BackupDataKeyScope keys) buildArchive,
    void Function()? check,
  }) async {
    return createWrappedEncryptedBackupStreamScoped(
      keyMaterial: keyMaterial,
      target: target,
      check: check,
      buildArchive: (keys) async =>
          BackupArchiveSource.file(await buildArchive(keys)),
    );
  }

  /// The ZIP and envelope share one worker and never stage a plaintext ZIP.
  Future<File> createWrappedEncryptedBackupStreamScoped({
    required BackupEncryptionKeyMaterial keyMaterial,
    required File target,
    required Future<BackupArchiveSource> Function(BackupDataKeyScope keys)
    buildArchive,
    void Function()? check,
  }) async {
    _requireSupportedArgon2idMaterial(keyMaterial);
    final bytes = _generateRandomBytes(BackupEncryptionService._keyLength);
    final key = SecretKeyData(bytes, overwriteWhenDestroyed: true);
    final scope = _BackupDataKeyScope(key);
    try {
      final archive = await buildArchive(scope);
      check?.call();
      final noncePrefix = _generateRandomBytes(8);
      final metadata =
          jsonDecode(utf8.decode(await _wrappedMetadata(bytes, keyMaterial)))
              as Map<String, dynamic>;
      metadata['chunk_size'] = _archiveChunkBytes;
      metadata['nonce_prefix'] = base64Encode(noncePrefix);
      final raw = Uint8List.fromList(utf8.encode(jsonEncode(metadata)));
      final prefix = _recordEnvelopePrefix(raw);
      await _runBackupCryptoWorker(
        _BackupCryptoJob.encrypt(archive, target, bytes, prefix, noncePrefix),
        check,
      );
      return target;
    } finally {
      await scope.close();
      key.destroy();
      bytes.fillRange(0, bytes.length, 0);
    }
  }

  Future<File> createUnencryptedBackupFile({
    required File archive,
    required File target,
    void Function()? check,
  }) async {
    Stream<List<int>> envelope() async* {
      yield const BackupFileHeader(
        fileVersion: BackupFileHeader.versionUnencrypted,
      ).toBytes();
      yield* archive.openRead();
    }

    await BackupBlob.writeStream(envelope(), target, check: check);
    return target;
  }

  Future<File> createUnencryptedBackupStream({
    required BackupArchiveSource archive,
    required File target,
    void Function()? check,
  }) async {
    Stream<List<int>> envelope() async* {
      yield const BackupFileHeader(
        fileVersion: BackupFileHeader.versionUnencrypted,
      ).toBytes();
      yield* archive.open(check: check);
    }

    await BackupBlob.writeStream(envelope(), target, check: check);
    return target;
  }

  /// Only the owned temp file receives bytes until every record and final tag
  /// passes. Legacy GCM likewise verifies its complete tag before admission.
  Future<T> consumeBackupFileScoped<T>({
    required File file,
    required File archive,
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    required Future<T> Function(File archive, BackupDataKeyScope? keys) consume,
    void Function()? check,
  }) async {
    final input = await file.open();
    SecretKey? key;
    Uint8List? keyBytes;
    _BackupDataKeyScope? scope;
    try {
      final size = await input.length();
      if (size > _maximumEnvelopeBytes) {
        throw const BackupException(
          'Backup envelope exceeds the supported size limit of '
          '$_maximumEnvelopeBytes bytes',
          BackupErrorType.sizeLimitExceeded,
        );
      }
      Future<Uint8List> read(int length) async {
        check?.call();
        final bytes = await input.read(length);
        if (bytes.length != length) throw _truncatedBackup();
        return bytes;
      }

      final header = BackupFileHeader.fromBytes(await read(8));
      if (header == null) {
        throw const BackupException(
          'Invalid backup file format',
          BackupErrorType.corruptedBackup,
        );
      }
      if (header.fileVersion == BackupFileHeader.versionUnencrypted) {
        await BackupBlob.writeStream(
          file.openRead(8),
          archive,
          expectedBytes: size - 8,
          check: check,
        );
        return await consume(archive, null);
      }
      Uint8List? envelopePrefix;
      Uint8List? recordNonce;
      if (header.fileVersion == BackupFileHeader.versionWrappedEncrypted ||
          header.fileVersion == BackupFileHeader.versionChunkedEncrypted) {
        final metadataLength = BackupEncryptionService._readUint32(
          await read(4),
          0,
        );
        if (metadataLength == 0 || metadataLength > 64 * 1024) {
          throw _truncatedBackup();
        }
        final raw = await read(metadataLength);
        final metadata = _parseMetadata(raw);
        _validateWrappedMetadata(metadata);
        if (header.fileVersion == BackupFileHeader.versionChunkedEncrypted) {
          recordNonce = _validateRecordMetadata(metadata);
          envelopePrefix = _recordEnvelopePrefix(raw);
        }
        keyBytes = await _unwrapDataKey(
          metadata: metadata,
          securityKey: securityKey,
          keyMaterial: keyMaterial,
        );
        key = SecretKeyData(keyBytes, overwriteWhenDestroyed: true);
        scope = _BackupDataKeyScope(key);
      } else if (header.fileVersion == BackupFileHeader.versionEncrypted) {
        if (securityKey == null || securityKey.isEmpty) {
          throw const BackupException(
            'Security key required for encrypted backup',
            BackupErrorType.invalidSecurityKey,
          );
        }
        key = await deriveKey(
          securityKey,
          await read(BackupEncryptionService._saltLength),
        );
      } else {
        throw const BackupException(
          'Unsupported backup file version',
          BackupErrorType.incompatibleVersion,
        );
      }
      final start = await input.position();
      final dataKey = Uint8List.fromList(await key.extractBytes());
      try {
        await _runBackupCryptoWorker(
          _BackupCryptoJob.decrypt(
            file,
            archive,
            dataKey,
            envelopePrefix,
            recordNonce,
            start,
            size,
          ),
          check,
        );
      } finally {
        dataKey.fillRange(0, dataKey.length, 0);
      }
      check?.call();
      return await consume(archive, scope);
    } finally {
      await scope?.close();
      key?.destroy();
      keyBytes?.fillRange(0, keyBytes.length, 0);
      await input.close();
      if (await archive.exists()) await archive.delete();
    }
  }

  Stream<List<int>> _decryptRecords(
    SecretKey key,
    Uint8List prefix,
    Uint8List nonce,
    Future<Uint8List> Function(int) read,
    Future<bool> Function() atEnd,
  ) async* {
    var index = 0;
    var total = 0;
    BackupBuffers.acquire(3 * _archiveChunkBytes);
    try {
      while (true) {
        final record = await read(9);
        final data = ByteData.sublistView(record);
        final length = data.getUint32(4);
        final finalRecord = record[8] == 1;
        if (data.getUint32(0) != index ||
            record[8] > 1 ||
            finalRecord && length != 8 ||
            !finalRecord && (length == 0 || length > _archiveChunkBytes) ||
            total + length > _maximumEnvelopeBytes) {
          throw _truncatedBackup();
        }
        final sealed = await read(length);
        final tag = await read(16);
        late List<int> plain;
        try {
          plain = await _aesGcm.decrypt(
            SecretBox(sealed, nonce: _recordNonce(nonce, index), mac: Mac(tag)),
            secretKey: key,
            aad: [...prefix, ...record],
          );
        } on SecretBoxAuthenticationError {
          throw BackupException(
            'Backup record authentication failed',
            index == 0
                ? BackupErrorType.invalidSecurityKey
                : BackupErrorType.corruptedBackup,
          );
        }
        if (finalRecord) {
          if (ByteData.sublistView(Uint8List.fromList(plain)).getUint64(0) !=
                  total ||
              !await atEnd()) {
            throw _truncatedBackup();
          }
          break;
        }
        total += length;
        index++;
        yield plain;
      }
    } finally {
      BackupBuffers.release(3 * _archiveChunkBytes);
    }
  }

  /// Compatibility adapter for callers explicitly requesting a byte result.
  /// The production file pipeline never uses this collector.
  Future<T> _consumeChunkedBytes<T>(
    Uint8List bytes,
    String? securityKey,
    BackupEncryptionKeyMaterial? material,
    Future<T> Function(Uint8List, BackupDataKeyScope?) consume,
  ) async {
    var offset = 8;
    Future<Uint8List> read(int length) async {
      if (length > bytes.length - offset) throw _truncatedBackup();
      final result = Uint8List.sublistView(bytes, offset, offset + length);
      offset += length;
      return result;
    }

    final length = BackupEncryptionService._readUint32(await read(4), 0);
    if (length == 0 || length > 64 * 1024) throw _truncatedBackup();
    final raw = await read(length);
    final metadata = _parseMetadata(raw);
    _validateWrappedMetadata(metadata);
    final nonce = _validateRecordMetadata(metadata);
    final keyBytes = await _unwrapDataKey(
      metadata: metadata,
      securityKey: securityKey,
      keyMaterial: material,
    );
    final key = SecretKeyData(keyBytes, overwriteWhenDestroyed: true);
    final scope = _BackupDataKeyScope(key);
    try {
      final output = BytesBuilder(copy: false);
      await for (final chunk in _decryptRecords(
        key,
        _recordEnvelopePrefix(raw),
        nonce,
        read,
        () async => offset == bytes.length,
      )) {
        if (output.length + chunk.length > 256 * 1024 * 1024) {
          throw const BackupException(
            'Backup envelope exceeds the supported in-memory size limit',
            BackupErrorType.sizeLimitExceeded,
          );
        }
        output.add(chunk);
      }
      return await consume(output.takeBytes(), scope);
    } finally {
      await scope.close();
      key.destroy();
      keyBytes.fillRange(0, keyBytes.length, 0);
    }
  }
}

Map<String, dynamic> _parseMetadata(Uint8List raw) {
  try {
    return jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
  } catch (error) {
    throw BackupException(
      'Invalid wrapped backup encryption metadata',
      BackupErrorType.corruptedBackup,
      error,
    );
  }
}

Uint8List _validateRecordMetadata(Map<String, dynamic> metadata) {
  try {
    final nonce = base64Decode(metadata['nonce_prefix'] as String);
    if (nonce.length != 8 || metadata['chunk_size'] != _archiveChunkBytes) {
      throw _truncatedBackup();
    }
    return nonce;
  } on BackupException {
    rethrow;
  } catch (error) {
    throw BackupException(
      'Invalid wrapped backup encryption metadata',
      BackupErrorType.corruptedBackup,
      error,
    );
  }
}

Uint8List _recordEnvelopePrefix(Uint8List metadata) {
  final bytes = Uint8List(12 + metadata.length);
  bytes.setRange(
    0,
    8,
    const BackupFileHeader(
      fileVersion: BackupFileHeader.versionChunkedEncrypted,
    ).toBytes(),
  );
  ByteData.sublistView(bytes).setUint32(8, metadata.length);
  bytes.setRange(12, bytes.length, metadata);
  return bytes;
}

Uint8List _recordPrefix(int index, int length, bool finalRecord) {
  final bytes = Uint8List(9);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, index);
  data.setUint32(4, length);
  bytes[8] = finalRecord ? 1 : 0;
  return bytes;
}

Uint8List _recordNonce(Uint8List prefix, int index) {
  final bytes = Uint8List(12)..setRange(0, 8, prefix);
  ByteData.sublistView(bytes).setUint32(8, index);
  return bytes;
}

Uint8List _recordTotal(int total) {
  final bytes = Uint8List(8);
  ByteData.sublistView(bytes).setUint64(0, total);
  return bytes;
}

BackupException _truncatedBackup() => const BackupException(
  'Invalid backup file: missing metadata or ciphertext',
  BackupErrorType.corruptedBackup,
);
