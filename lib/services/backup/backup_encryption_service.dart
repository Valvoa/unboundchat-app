// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart' show DartAesCtr;

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_service.dart';
import '../sync/crypto_isolate.dart' as crypto_isolate;
import 'backup_models.dart';
import 'backup_blob.dart';
import 'backup_file_service.dart';

part 'backup_stream_encryption.dart';
part 'backup_legacy_gcm.dart';
part 'backup_crypto_worker.dart';

/// AES-256-GCM encryption for backup payloads.
///
/// New wrapped backups use Argon2id-derived passphrase wrapping keys. Legacy
/// PBKDF2 envelopes remain read-only compatible. Heavy crypto work is
/// dispatched through [crypto_isolate] to keep the UI thread responsive.
/// See `docs/backup_encryption.md` for the versioned on-disk formats.
class BackupEncryptionService {
  BackupEncryptionService({
    crypto_isolate.Argon2idParameters argon2idParameters =
        crypto_isolate.argon2idV1Parameters,
    this.currentArgon2idProfileVersion = 1,
    Map<int, crypto_isolate.Argon2idParameters>? supportedArgon2idProfiles,
  }) : argon2idParameters = argon2idParameters,
       _supportedArgon2idProfiles = Map.unmodifiable(
         supportedArgon2idProfiles ?? {1: argon2idParameters},
       ) {
    final currentProfile =
        _supportedArgon2idProfiles[currentArgon2idProfileVersion];
    if (currentProfile == null ||
        !_sameArgon2idParameters(currentProfile, argon2idParameters)) {
      throw ArgumentError.value(
        currentArgon2idProfileVersion,
        'currentArgon2idProfileVersion',
        'must identify argon2idParameters in supportedArgon2idProfiles',
      );
    }
  }

  final crypto_isolate.Argon2idParameters argon2idParameters;
  final int currentArgon2idProfileVersion;
  final Map<int, crypto_isolate.Argon2idParameters> _supportedArgon2idProfiles;

  static const int _legacyPbkdf2Iterations = 100000;
  static const int _saltLength = 32;
  static const int _keyLength = 32; // 256 bits
  static const int _nonceLength = 12; // 96 bits for GCM
  static const int _legacyWrappedEnvelopeVersion = 1;
  static const int _wrappedEnvelopeVersion = 2;

  final _aesGcm = AesGcm.with256bits();

  /// Generate a random salt for key derivation
  Uint8List generateSalt() {
    final random = SecureRandom.defaultRandom;
    final salt = Uint8List(_saltLength);
    for (int i = 0; i < _saltLength; i++) {
      salt[i] = random.nextInt(256);
    }
    return salt;
  }

  /// Generate a random nonce for AES-GCM
  Uint8List _generateNonce() {
    final random = SecureRandom.defaultRandom;
    final nonce = Uint8List(_nonceLength);
    for (int i = 0; i < _nonceLength; i++) {
      nonce[i] = random.nextInt(256);
    }
    return nonce;
  }

  /// Derives a key for legacy PBKDF2 backup formats.
  Future<SecretKey> deriveKey(String securityKey, Uint8List salt) async {
    final keyBytes = await crypto_isolate.deriveKeyInBackground(
      passphrase: securityKey,
      salt: salt,
      iterations: _legacyPbkdf2Iterations,
      keyLengthBytes: _keyLength,
    );
    return SecretKey(keyBytes);
  }

  /// Encrypt data with AES-256-GCM
  /// Returns: [nonce (12 bytes)][ciphertext][mac (16 bytes)]
  ///
  /// Uses background isolate for data > 64KB to prevent ANR on Android.
  Future<Uint8List> encrypt(Uint8List data, SecretKey key) async {
    final nonce = _generateNonce();

    // Use isolate for large data (backup archives are typically MBs)
    if (crypto_isolate.shouldUseIsolate(data.length)) {
      final keyBytes = await key.extractBytes();
      final result = await crypto_isolate.encryptInBackground(
        data: data,
        keyBytes: Uint8List.fromList(keyBytes),
        nonce: nonce,
      );

      final combined = Uint8List(
        _nonceLength + result.ciphertext.length + result.mac.length,
      );
      int offset = 0;
      combined.setRange(offset, offset + _nonceLength, nonce);
      offset += _nonceLength;
      combined.setRange(
        offset,
        offset + result.ciphertext.length,
        result.ciphertext,
      );
      offset += result.ciphertext.length;
      combined.setRange(offset, offset + result.mac.length, result.mac);
      return combined;
    }

    final secretBox = await _aesGcm.encrypt(data, secretKey: key, nonce: nonce);

    // Combine: nonce + ciphertext + mac
    final result = Uint8List(
      _nonceLength + secretBox.cipherText.length + secretBox.mac.bytes.length,
    );

    int offset = 0;
    result.setRange(offset, offset + _nonceLength, nonce);
    offset += _nonceLength;
    result.setRange(
      offset,
      offset + secretBox.cipherText.length,
      secretBox.cipherText,
    );
    offset += secretBox.cipherText.length;
    result.setRange(
      offset,
      offset + secretBox.mac.bytes.length,
      secretBox.mac.bytes,
    );

    return result;
  }

  /// Decrypt data with AES-256-GCM
  /// Input format: [nonce (12 bytes)][ciphertext][mac (16 bytes)]
  ///
  /// Uses background isolate for data > 64KB to prevent ANR on Android.
  Future<Uint8List> decrypt(Uint8List encryptedData, SecretKey key) async {
    if (encryptedData.length < _nonceLength + 16) {
      throw const BackupException(
        'Encrypted data too short',
        BackupErrorType.corruptedBackup,
      );
    }

    // Extract nonce
    final nonce = encryptedData.sublist(0, _nonceLength);

    // Extract ciphertext (everything except nonce and mac)
    final ciphertext = encryptedData.sublist(
      _nonceLength,
      encryptedData.length - 16,
    );

    // Extract MAC
    final mac = encryptedData.sublist(encryptedData.length - 16);

    // Use isolate for large data
    if (crypto_isolate.shouldUseIsolate(ciphertext.length)) {
      final keyBytes = await key.extractBytes();
      try {
        return await crypto_isolate.decryptInBackground(
          ciphertext: ciphertext,
          mac: Uint8List.fromList(mac),
          keyBytes: Uint8List.fromList(keyBytes),
          nonce: nonce,
        );
      } on SecretBoxAuthenticationError {
        throw const BackupException(
          'Invalid security key or corrupted data',
          BackupErrorType.invalidSecurityKey,
        );
      }
    }

    try {
      final secretBox = SecretBox(ciphertext, nonce: nonce, mac: Mac(mac));

      final decrypted = await _aesGcm.decrypt(secretBox, secretKey: key);

      return Uint8List.fromList(decrypted);
    } catch (e) {
      if (e is SecretBoxAuthenticationError) {
        throw const BackupException(
          'Invalid security key or corrupted data',
          BackupErrorType.invalidSecurityKey,
        );
      }
      throw BackupException(
        'Decryption failed: $e',
        BackupErrorType.decryptionFailed,
        e,
      );
    }
  }

  /// Creates a read-only compatibility fixture for legacy PBKDF2 backups.
  @visibleForTesting
  Future<Uint8List> createLegacyEncryptedBackupForTesting({
    required Uint8List archiveData,
    required String securityKey,
  }) async {
    AppLogger.instance.event(
      LogEvents.backupEncryptionTrace,
      fields: {
        'phase': LogValue.token('legacy_encrypt_start'),
        'byteCount': LogValue.count(archiveData.length),
      },
    );

    // Generate salt for this backup
    final salt = generateSalt();

    // Derive key from security key
    final key = await deriveKey(securityKey, salt);

    // Encrypt the archive
    final encryptedData = await encrypt(archiveData, key);

    // Create header with encrypted version
    const header = BackupFileHeader(
      fileVersion: BackupFileHeader.versionEncrypted,
    );

    // Combine: header + salt + encrypted data
    final result = Uint8List(
      BackupFileHeader.headerSize + _saltLength + encryptedData.length,
    );

    int offset = 0;
    result.setRange(
      offset,
      offset + BackupFileHeader.headerSize,
      header.toBytes(),
    );
    offset += BackupFileHeader.headerSize;
    result.setRange(offset, offset + _saltLength, salt);
    offset += _saltLength;
    result.setRange(offset, offset + encryptedData.length, encryptedData);

    AppLogger.instance.event(
      LogEvents.backupEncryptionTrace,
      fields: {
        'phase': LogValue.token('legacy_encrypt_complete'),
        'byteCount': LogValue.count(result.length),
      },
    );

    return result;
  }

  /// Builds one-shot Argon2id wrapping material for a user-supplied password.
  ///
  /// The random device wrapping key is intentionally not persisted. Portable
  /// restore uses the passphrase wrap; scheduled backups use durable material
  /// supplied by [SecureStorageService] instead.
  Future<BackupEncryptionKeyMaterial> createKeyMaterialFromPassphrase(
    String passphrase,
  ) async {
    if (passphrase.isEmpty) {
      throw const BackupException(
        'Security key required for encrypted backup',
        BackupErrorType.invalidSecurityKey,
      );
    }
    final salt = generateSalt();
    final passphraseKey = await crypto_isolate.deriveArgon2idKeyInBackground(
      secret: Uint8List.fromList(utf8.encode(passphrase)),
      salt: salt,
      parameters: argon2idParameters,
    );
    return BackupEncryptionKeyMaterial(
      passphraseKdfSalt: base64Encode(salt),
      passphraseWrappingKey: base64Encode(passphraseKey),
      deviceWrappingKey: base64Encode(_generateRandomBytes(_keyLength)),
      passphraseKdf: BackupPassphraseKdf.argon2id,
      argon2idParameters: argon2idParameters,
      argon2idProfileVersion: currentArgon2idProfileVersion,
    );
  }

  /// Creates a wrapped encrypted backup with a versioned Argon2id envelope.
  ///
  /// The archive uses a random data key wrapped by both passphrase-derived and
  /// device-local keys.
  Future<Uint8List> createWrappedEncryptedBackup({
    required Uint8List archiveData,
    required BackupEncryptionKeyMaterial keyMaterial,
  }) => createWrappedEncryptedBackupScoped(
    keyMaterial: keyMaterial,
    buildArchive: (_) async => archiveData,
  );

  /// Allocates the random outer key before portable media capture begins.
  Future<Uint8List> createWrappedEncryptedBackupScoped({
    required BackupEncryptionKeyMaterial keyMaterial,
    required Future<Uint8List> Function(BackupDataKeyScope keys) buildArchive,
  }) async {
    _requireSupportedArgon2idMaterial(keyMaterial);
    final dataKeyBytes = _generateRandomBytes(_keyLength);
    final dataKey = SecretKeyData(dataKeyBytes, overwriteWhenDestroyed: true);
    final scope = _BackupDataKeyScope(dataKey);
    try {
      late Uint8List archiveData;
      try {
        archiveData = await buildArchive(scope);
      } finally {
        await scope.close();
      }
      _requireSupportedArgon2idMaterial(keyMaterial);
      AppLogger.instance.event(
        LogEvents.backupEncryptionTrace,
        fields: {
          'phase': LogValue.token('wrapped_encrypt_start'),
          'byteCount': LogValue.count(archiveData.length),
        },
      );

      final encryptedArchive = await encrypt(archiveData, dataKey);

      const header = BackupFileHeader(
        fileVersion: BackupFileHeader.versionWrappedEncrypted,
      );
      final metadata = await _wrappedMetadata(dataKeyBytes, keyMaterial);

      final result = Uint8List(
        BackupFileHeader.headerSize +
            4 +
            metadata.length +
            encryptedArchive.length,
      );
      var offset = 0;
      result.setRange(
        offset,
        offset + BackupFileHeader.headerSize,
        header.toBytes(),
      );
      offset += BackupFileHeader.headerSize;
      _writeUint32(result, offset, metadata.length);
      offset += 4;
      result.setRange(offset, offset + metadata.length, metadata);
      offset += metadata.length;
      result.setRange(
        offset,
        offset + encryptedArchive.length,
        encryptedArchive,
      );

      AppLogger.instance.event(
        LogEvents.backupEncryptionTrace,
        fields: {
          'phase': LogValue.token('wrapped_encrypt_complete'),
          'byteCount': LogValue.count(result.length),
        },
      );
      return result;
    } finally {
      await scope.close();
      dataKey.destroy();
      dataKeyBytes.fillRange(0, dataKeyBytes.length, 0);
    }
  }

  Future<Uint8List> _wrappedMetadata(
    Uint8List dataKeyBytes,
    BackupEncryptionKeyMaterial keyMaterial,
  ) async {
    final passphraseWrappedKey = await encrypt(
      dataKeyBytes,
      SecretKey(_decodeKeyMaterial(keyMaterial.passphraseWrappingKey)),
    );
    final deviceWrappedKey = await encrypt(
      dataKeyBytes,
      SecretKey(_decodeKeyMaterial(keyMaterial.deviceWrappingKey)),
    );

    return Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'version': _wrappedEnvelopeVersion,
          'algorithm': 'AES-256-GCM',
          'kdf': 'ARGON2ID',
          'kdf_version': keyMaterial.argon2idProfileVersion,
          'memory_kib': keyMaterial.argon2idParameters.memoryKiB,
          'iterations': keyMaterial.argon2idParameters.iterations,
          'parallelism': keyMaterial.argon2idParameters.parallelism,
          'key_length': keyMaterial.argon2idParameters.keyLengthBytes,
          if (keyMaterial.passphraseKdf ==
              BackupPassphraseKdf.argon2idAfterPbkdf2Sha256) ...{
            'prehash': 'PBKDF2-SHA256',
            'prehash_iterations': _legacyPbkdf2Iterations,
          },
          'passphrase_salt': keyMaterial.passphraseKdfSalt,
          'wraps': [
            {
              'type': 'passphrase',
              'wrapped_key': base64Encode(passphraseWrappedKey),
            },
            {'type': 'device', 'wrapped_key': base64Encode(deviceWrappedKey)},
          ],
        }),
      ),
    );
  }

  /// Create an unencrypted backup file with header
  Uint8List createUnencryptedBackup({required Uint8List archiveData}) {
    // Create header with unencrypted version
    const header = BackupFileHeader(
      fileVersion: BackupFileHeader.versionUnencrypted,
    );

    // Combine: header + raw archive data
    final result = Uint8List(BackupFileHeader.headerSize + archiveData.length);

    result.setRange(0, BackupFileHeader.headerSize, header.toBytes());
    result.setRange(BackupFileHeader.headerSize, result.length, archiveData);

    return result;
  }

  /// Check if a backup file is encrypted
  bool isBackupEncrypted(Uint8List fileData) {
    final header = BackupFileHeader.fromBytes(fileData);
    if (header == null) return true; // Assume encrypted if invalid
    return header.isEncrypted;
  }

  int? getBackupFileVersion(Uint8List fileData) {
    return BackupFileHeader.fromBytes(fileData)?.fileVersion;
  }

  /// Extract archive data from backup file (handles both encrypted and unencrypted)
  Future<Uint8List> extractBackupData({
    required Uint8List fileData,
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
  }) async {
    AppLogger.instance.event(
      LogEvents.backupEncryptionTrace,
      fields: {
        'phase': LogValue.token('extract_start'),
        'byteCount': LogValue.count(fileData.length),
      },
    );

    // Validate header
    final header = BackupFileHeader.fromBytes(fileData);
    if (header == null) {
      AppLogger.instance.event(
        LogEvents.backupEncryptionInputBlocked,
        fields: {'reason': LogValue.token('invalid_header')},
      );
      throw const BackupException(
        'Invalid backup file format',
        BackupErrorType.corruptedBackup,
      );
    }

    if (header.fileVersion == BackupFileHeader.versionChunkedEncrypted) {
      return _consumeChunkedBytes(
        fileData,
        securityKey,
        keyMaterial,
        (archive, _) async => archive,
      );
    }
    if (header.fileVersion != BackupFileHeader.versionEncrypted &&
        header.fileVersion != BackupFileHeader.versionUnencrypted &&
        header.fileVersion != BackupFileHeader.versionWrappedEncrypted) {
      AppLogger.instance.event(
        LogEvents.backupEncryptionInputBlocked,
        fields: {
          'reason': LogValue.token('unsupported_version'),
          'version': LogValue.number(header.fileVersion),
        },
      );
      throw BackupException(
        'Unsupported backup file version ${header.fileVersion}',
        BackupErrorType.incompatibleVersion,
      );
    }

    // Handle unencrypted backup
    if (!header.isEncrypted) {
      AppLogger.instance.event(
        LogEvents.backupEncryptionTrace,
        fields: {'phase': LogValue.token('extract_unencrypted')},
      );
      return fileData.sublist(BackupFileHeader.headerSize);
    }

    if (header.fileVersion == BackupFileHeader.versionWrappedEncrypted) {
      return _extractWrappedBackupData(
        fileData: fileData,
        securityKey: securityKey,
        keyMaterial: keyMaterial,
      );
    }

    // Handle encrypted backup
    if (securityKey == null || securityKey.isEmpty) {
      AppLogger.instance.event(
        LogEvents.backupEncryptionInputBlocked,
        fields: {'reason': LogValue.token('security_key_missing')},
      );
      throw const BackupException(
        'Security key required for encrypted backup',
        BackupErrorType.invalidSecurityKey,
      );
    }

    // Extract salt
    const saltStart = BackupFileHeader.headerSize;
    const saltEnd = saltStart + _saltLength;
    if (fileData.length < saltEnd) {
      throw const BackupException(
        'Invalid backup file: missing salt',
        BackupErrorType.corruptedBackup,
      );
    }
    final salt = fileData.sublist(saltStart, saltEnd);

    // Extract encrypted data
    final encryptedData = fileData.sublist(saltEnd);

    AppLogger.instance.event(
      LogEvents.backupEncryptionTrace,
      fields: {
        'phase': LogValue.token('decrypt_start'),
        'byteCount': LogValue.count(encryptedData.length),
      },
    );

    // Derive key and decrypt
    final key = await deriveKey(securityKey, Uint8List.fromList(salt));
    final decrypted = await decrypt(encryptedData, key);

    AppLogger.instance.event(
      LogEvents.backupEncryptionTrace,
      fields: {
        'phase': LogValue.token('decrypt_complete'),
        'byteCount': LogValue.count(decrypted.length),
      },
    );

    return decrypted;
  }

  /// Decrypt a backup file (legacy method, calls extractBackupData)
  Future<Uint8List> decryptBackup({
    required Uint8List fileData,
    required String securityKey,
  }) async {
    return extractBackupData(fileData: fileData, securityKey: securityKey);
  }

  /// Creates manifest metadata for a legacy direct-PBKDF2 backup.
  BackupEncryptionInfo createEncryptionInfo(Uint8List salt) {
    return BackupEncryptionInfo(
      algorithm: 'AES-256-GCM',
      kdf: 'PBKDF2-SHA256',
      kdfIterations: _legacyPbkdf2Iterations,
      salt: base64Encode(salt),
    );
  }

  /// Creates manifest metadata matching a wrapped Argon2id envelope.
  BackupEncryptionInfo createWrappedEncryptionInfo(
    BackupEncryptionKeyMaterial keyMaterial,
  ) {
    _requireSupportedArgon2idMaterial(keyMaterial);
    final usesPrehash =
        keyMaterial.passphraseKdf ==
        BackupPassphraseKdf.argon2idAfterPbkdf2Sha256;
    return BackupEncryptionInfo(
      algorithm: 'AES-256-GCM',
      kdf: 'ARGON2ID',
      kdfIterations: keyMaterial.argon2idParameters.iterations,
      salt: keyMaterial.passphraseKdfSalt,
      kdfMemoryKiB: keyMaterial.argon2idParameters.memoryKiB,
      kdfParallelism: keyMaterial.argon2idParameters.parallelism,
      kdfPrehash: usesPrehash ? 'PBKDF2-SHA256' : null,
      kdfPrehashIterations: usesPrehash ? _legacyPbkdf2Iterations : null,
      kdfVersion: keyMaterial.argon2idProfileVersion,
      keyLength: keyMaterial.argon2idParameters.keyLengthBytes,
    );
  }

  /// Decrypt API keys
  Future<Map<String, String>> decryptApiKeys({
    required String encryptedData,
    required String securityKey,
  }) async {
    try {
      final combined = base64Decode(encryptedData);

      if (combined.length < _saltLength + _nonceLength + 16) {
        throw const BackupException(
          'Invalid encrypted API keys data',
          BackupErrorType.corruptedBackup,
        );
      }

      final salt = combined.sublist(0, _saltLength);
      final encrypted = combined.sublist(_saltLength);

      final key = await deriveKey(securityKey, Uint8List.fromList(salt));
      final decrypted = await decrypt(Uint8List.fromList(encrypted), key);

      final jsonStr = utf8.decode(decrypted);
      final map = jsonDecode(jsonStr) as Map<String, dynamic>;

      return map.map((key, value) => MapEntry(key, value as String));
    } catch (e) {
      if (e is BackupException) rethrow;
      throw BackupException(
        'Failed to decrypt API keys: $e',
        BackupErrorType.decryptionFailed,
        e,
      );
    }
  }

  /// Validate that a security key can decrypt a backup file
  /// Returns true if valid, false otherwise
  Future<bool> validateSecurityKey({
    required Uint8List fileData,
    required String securityKey,
  }) async {
    try {
      await decryptBackup(fileData: fileData, securityKey: securityKey);
      return true;
    } on BackupException catch (e) {
      if (e.type == BackupErrorType.invalidSecurityKey) {
        return false;
      }
      rethrow;
    }
  }

  /// Consumes a backup while its random outer-key capability is still alive.
  /// Legacy formats supply no portable-media key and keep their existing parser.
  Future<T> consumeBackupDataScoped<T>({
    required Uint8List fileData,
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    required Future<T> Function(Uint8List archive, BackupDataKeyScope? keys)
    consume,
  }) async {
    if (BackupFileHeader.fromBytes(fileData)?.fileVersion ==
        BackupFileHeader.versionChunkedEncrypted) {
      return _consumeChunkedBytes(fileData, securityKey, keyMaterial, consume);
    }
    if (BackupFileHeader.fromBytes(fileData)?.fileVersion ==
        BackupFileHeader.versionWrappedEncrypted) {
      return _consumeWrappedBackupData(
        fileData: fileData,
        securityKey: securityKey,
        keyMaterial: keyMaterial,
        consume: consume,
      );
    }
    final archive = await extractBackupData(
      fileData: fileData,
      securityKey: securityKey,
      keyMaterial: keyMaterial,
    );
    return consume(archive, null);
  }

  Future<Uint8List> _extractWrappedBackupData({
    required Uint8List fileData,
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
  }) => _consumeWrappedBackupData(
    fileData: fileData,
    securityKey: securityKey,
    keyMaterial: keyMaterial,
    consume: (archive, _) async => archive,
  );

  Future<T> _consumeWrappedBackupData<T>({
    required Uint8List fileData,
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    required Future<T> Function(Uint8List archive, BackupDataKeyScope keys)
    consume,
  }) async {
    if (fileData.length < BackupFileHeader.headerSize + 4) {
      throw const BackupException(
        'Invalid v2 backup file: missing metadata length',
        BackupErrorType.corruptedBackup,
      );
    }

    final metadataLength = _readUint32(fileData, BackupFileHeader.headerSize);
    const metadataStart = BackupFileHeader.headerSize + 4;
    final metadataEnd = metadataStart + metadataLength;
    if (metadataLength <= 0 || fileData.length <= metadataEnd) {
      throw const BackupException(
        'Invalid v2 backup file: missing metadata or ciphertext',
        BackupErrorType.corruptedBackup,
      );
    }

    late final Map<String, dynamic> metadata;
    try {
      metadata =
          jsonDecode(utf8.decode(fileData.sublist(metadataStart, metadataEnd)))
              as Map<String, dynamic>;
    } catch (e) {
      throw BackupException(
        'Invalid v2 backup metadata: $e',
        BackupErrorType.corruptedBackup,
        e,
      );
    }

    _validateWrappedMetadata(metadata);

    final dataKey = await _unwrapDataKey(
      metadata: metadata,
      securityKey: securityKey,
      keyMaterial: keyMaterial,
    );
    final key = SecretKeyData(dataKey, overwriteWhenDestroyed: true);
    final scope = _BackupDataKeyScope(key);
    try {
      final encryptedArchive = fileData.sublist(metadataEnd);
      final archive = await decrypt(encryptedArchive, key);
      return await consume(archive, scope);
    } finally {
      await scope.close();
      key.destroy();
      dataKey.fillRange(0, dataKey.length, 0);
    }
  }

  Future<Uint8List> _unwrapDataKey({
    required Map<String, dynamic> metadata,
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
  }) async {
    final wraps = (metadata['wraps'] as List<dynamic>)
        .whereType<Map<String, dynamic>>();

    if (securityKey != null && securityKey.isNotEmpty) {
      final passphraseWrap = wraps.firstWhere(
        (wrap) => wrap['type'] == 'passphrase',
        orElse: () => const {},
      );
      if (passphraseWrap.isNotEmpty) {
        final wrappingKey = await _derivePassphraseWrappingKey(
          securityKey,
          metadata,
        );
        try {
          return await decrypt(
            base64Decode(passphraseWrap['wrapped_key'] as String),
            wrappingKey,
          );
        } on BackupException catch (error) {
          if (error.type == BackupErrorType.invalidSecurityKey) {
            rethrow;
          }
          throw const BackupException(
            'Invalid security key or corrupted wrapped key',
            BackupErrorType.invalidSecurityKey,
          );
        }
      }
    }

    if (keyMaterial != null) {
      final deviceWrap = wraps.firstWhere(
        (wrap) => wrap['type'] == 'device',
        orElse: () => const {},
      );
      if (deviceWrap.isNotEmpty) {
        try {
          return await decrypt(
            base64Decode(deviceWrap['wrapped_key'] as String),
            SecretKey(_decodeKeyMaterial(keyMaterial.deviceWrappingKey)),
          );
        } on BackupException catch (error) {
          if (error.type == BackupErrorType.invalidSecurityKey) {
            rethrow;
          }
        }
      }
    }

    throw const BackupException(
      'Security key required for encrypted backup',
      BackupErrorType.invalidSecurityKey,
    );
  }

  Future<SecretKey> _derivePassphraseWrappingKey(
    String securityKey,
    Map<String, dynamic> metadata,
  ) async {
    final salt = Uint8List.fromList(
      base64Decode(metadata['passphrase_salt'] as String),
    );
    if (metadata['version'] == _legacyWrappedEnvelopeVersion) {
      return deriveKey(securityKey, salt);
    }

    Uint8List secret = Uint8List.fromList(utf8.encode(securityKey));
    if (metadata['prehash'] == 'PBKDF2-SHA256') {
      final legacyKey = await deriveKey(securityKey, salt);
      secret = Uint8List.fromList(await legacyKey.extractBytes());
    }
    final profile = _supportedArgon2idProfiles[metadata['kdf_version']];
    if (profile == null) {
      throw const BackupException(
        'Unsupported Argon2id backup KDF version',
        BackupErrorType.incompatibleVersion,
      );
    }
    final keyBytes = await crypto_isolate.deriveArgon2idKeyInBackground(
      secret: secret,
      salt: salt,
      parameters: profile,
    );
    return SecretKey(keyBytes);
  }

  void _validateWrappedMetadata(Map<String, dynamic> metadata) {
    final version = metadata['version'];
    if (metadata['algorithm'] != 'AES-256-GCM' ||
        (version != _legacyWrappedEnvelopeVersion &&
            version != _wrappedEnvelopeVersion)) {
      throw const BackupException(
        'Unsupported wrapped backup encryption metadata',
        BackupErrorType.incompatibleVersion,
      );
    }

    try {
      final salt = base64Decode(metadata['passphrase_salt'] as String);
      if (salt.length != _saltLength ||
          metadata['key_length'] != _keyLength ||
          metadata['wraps'] is! List<dynamic>) {
        throw const FormatException('invalid wrapped backup fields');
      }
      _validateWrapEntries(metadata['wraps'] as List<dynamic>);
      if (version == _legacyWrappedEnvelopeVersion) {
        if (metadata['kdf'] != 'PBKDF2-SHA256' ||
            metadata['kdf_iterations'] != _legacyPbkdf2Iterations) {
          throw const BackupException(
            'Unsupported legacy backup KDF metadata',
            BackupErrorType.incompatibleVersion,
          );
        }
        return;
      }

      final validPrehash =
          metadata['prehash'] == null ||
          (metadata['prehash'] == 'PBKDF2-SHA256' &&
              metadata['prehash_iterations'] == _legacyPbkdf2Iterations);
      final profile = _supportedArgon2idProfiles[metadata['kdf_version']];
      if (metadata['kdf'] != 'ARGON2ID' ||
          profile == null ||
          metadata['memory_kib'] != profile.memoryKiB ||
          metadata['iterations'] != profile.iterations ||
          metadata['parallelism'] != profile.parallelism ||
          metadata['key_length'] != profile.keyLengthBytes ||
          !validPrehash) {
        throw const BackupException(
          'Unsupported Argon2id backup KDF metadata',
          BackupErrorType.incompatibleVersion,
        );
      }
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

  void _validateWrapEntries(List<dynamic> wraps) {
    if (wraps.isEmpty || wraps.length > 2) {
      throw const FormatException('invalid wrapped backup key count');
    }
    final types = <String>{};
    for (final entry in wraps) {
      if (entry is! Map<String, dynamic>) {
        throw const FormatException('invalid wrapped backup key');
      }
      final type = entry['type'];
      final wrappedKey = entry['wrapped_key'];
      if ((type != 'passphrase' && type != 'device') ||
          wrappedKey is! String ||
          !types.add(type as String) ||
          base64Decode(wrappedKey).length != _nonceLength + _keyLength + 16) {
        throw const FormatException('invalid wrapped backup key');
      }
    }
  }

  void _requireSupportedArgon2idMaterial(BackupEncryptionKeyMaterial material) {
    final profile = _supportedArgon2idProfiles[material.argon2idProfileVersion];
    if (profile == null ||
        !_sameArgon2idParameters(profile, material.argon2idParameters)) {
      throw const BackupException(
        'Unsupported Argon2id backup key parameters',
        BackupErrorType.incompatibleVersion,
      );
    }
  }

  Uint8List _generateRandomBytes(int length) {
    final random = SecureRandom.defaultRandom;
    final bytes = Uint8List(length);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = random.nextInt(256);
    }
    return bytes;
  }

  Uint8List _decodeKeyMaterial(String value) {
    final bytes = base64Decode(value);
    if (bytes.length != _keyLength) {
      throw const BackupException(
        'Invalid backup key material',
        BackupErrorType.invalidSecurityKey,
      );
    }
    return Uint8List.fromList(bytes);
  }

  static bool _sameArgon2idParameters(
    crypto_isolate.Argon2idParameters left,
    crypto_isolate.Argon2idParameters right,
  ) =>
      left.memoryKiB == right.memoryKiB &&
      left.iterations == right.iterations &&
      left.parallelism == right.parallelism &&
      left.keyLengthBytes == right.keyLengthBytes;

  static int _readUint32(Uint8List data, int offset) =>
      (data[offset] << 24) |
      (data[offset + 1] << 16) |
      (data[offset + 2] << 8) |
      data[offset + 3];

  static void _writeUint32(Uint8List data, int offset, int value) {
    data[offset] = (value >> 24) & 0xFF;
    data[offset + 1] = (value >> 16) & 0xFF;
    data[offset + 2] = (value >> 8) & 0xFF;
    data[offset + 3] = value & 0xFF;
  }
}

/// Operation-only derivation capability. It cannot return a key to its caller.
abstract interface class BackupDataKeyScope {
  Future<void> withDerivedKey({
    required Uint8List info,
    required Future<void> Function(SecretKey key) use,
  });
}

final class _BackupDataKeyScope implements BackupDataKeyScope {
  _BackupDataKeyScope(this._root);
  final SecretKey _root;
  bool _accepting = true;
  int _inFlight = 0;
  Completer<void>? _idle;
  Future<void>? _closing;

  @override
  Future<void> withDerivedKey({
    required Uint8List info,
    required Future<void> Function(SecretKey key) use,
  }) async {
    if (!_accepting) throw StateError('Backup key scope is closed');
    if (info.isEmpty || info.length > 4096) {
      throw ArgumentError('Invalid media key context');
    }
    _inFlight++;
    SecretKey? derived;
    try {
      derived = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: _root,
        nonce: utf8.encode('unboundchat-hermes-portable-key:v1'),
        info: info,
      );
      await use(derived);
    } finally {
      derived?.destroy();
      _inFlight--;
      if (_inFlight == 0) _idle?.complete();
    }
  }

  Future<void> close() {
    _accepting = false;
    return _closing ??= _inFlight == 0
        ? Future<void>.value()
        : (_idle ??= Completer<void>()).future;
  }
}
