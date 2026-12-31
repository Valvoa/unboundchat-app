// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/database/database.dart';
import '../../core/database/message_portability.dart';
import '../analytics/engagement_analytics_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_service.dart';
import '../storage/secure_storage_provider.dart';
import 'crypto_isolate.dart' as crypto_isolate;
import 'sync_encryption_types.dart';
import 'sync_auth_failure.dart' show SyncAuthContextChanged;

// Re-exported so existing importers of this library keep resolving the
// value types that moved out of it.
export 'sync_encryption_types.dart';

part 'sync_encryption_key_staging.dart';

/// In-memory E2E key material for the active account, plus how it got there.
///
/// [restoreOutcome] is retained so consumers can distinguish key material that
/// is absent from key material that is present but unusable. Both leave
/// [isInitialized] false, but they call for different user recovery, and
/// collapsing them is what made the locked-sync half-state silent.
class SyncEncryptionState {
  final SecretKey? _key;
  final SecretKey? _legacyKey;
  final Uint8List? salt;
  final SyncKeyRestoreOutcome? restoreOutcome;

  const SyncEncryptionState({
    SecretKey? key,
    SecretKey? legacyKey,
    this.salt,
    this.restoreOutcome,
  }) : _key = key,
       _legacyKey = legacyKey;

  bool get isInitialized => _key != null;
}

/// Service for end-to-end encryption of sync data.
///
/// New `v3:` payloads use the Argon2id key and authenticate an immutable row
/// context as AES-GCM associated data. `v2:` payloads use the same key without
/// associated data. The Argon2id input is
/// the historical PBKDF2-derived key so existing devices can harden their
/// persisted key without retaining the passphrase. Unprefixed v1 payloads
/// remain decryptable with the legacy key during the migration window.
class SyncEncryptionService extends Notifier<SyncEncryptionState> {
  static const String _v2CiphertextPrefix = 'v2:';
  static const String _v3CiphertextPrefix = 'v3:';
  static const int _currentOnlyKeyMaterialVersion =
      SyncKeyMaterialCodec.currentOnlyVersion;
  static const int _nonceLength = 12; // 96 bits for GCM

  /// Block sizes for padding (powers of 2)
  /// Messages are padded to the next block size to hide actual length
  /// Block sizes: 256B, 1KB, 4KB, 16KB, 64KB
  static const List<int> _blockSizes = [256, 1024, 4096, 16384, 65536];

  /// Magic header to identify padded messages (for backwards compatibility)
  /// "PAD1" = 0x50414431
  static const List<int> _paddingMagic = [0x50, 0x41, 0x44, 0x31];
  final Random _paddingRandom = Random.secure();

  final _aesGcm = AesGcm.with256bits();
  // Note: PBKDF2 key derivation is now done in crypto_isolate.dart
  // to prevent UI blocking during the CPU-intensive operation

  final SecureStorageService? _providedSecureStorage;
  late SecureStorageService _secureStorage;
  final EngagementAnalyticsService? _engagement;
  final crypto_isolate.Argon2idParameters argon2idParameters;
  final Map<int, crypto_isolate.Argon2idParameters> _supportedArgon2idProfiles;
  final bool _autoRestore;
  EngagementAnalyticsService? _providerEngagement;
  bool _argon2idWritesEnabled = false;
  bool _aadWritesEnabled = false;
  int _keyAcquisitionGeneration = 0;

  _SyncEncryptionKeyStaging get _keyStaging => _SyncEncryptionKeyStaging(
    readSecureStorage: () => _secureStorage,
    isCurrentAcquisition: _isCurrentAcquisition,
    readArgon2idParameters: () => argon2idParameters,
  );

  /// Constructor
  SyncEncryptionService({
    SecureStorageService? secureStorage,
    EngagementAnalyticsService? engagement,
    bool autoRestore = false,
    crypto_isolate.Argon2idParameters argon2idParameters =
        crypto_isolate.argon2idV1Parameters,
    Map<int, crypto_isolate.Argon2idParameters>? supportedArgon2idProfiles,
  }) : argon2idParameters = argon2idParameters,
       _supportedArgon2idProfiles =
           Map<int, crypto_isolate.Argon2idParameters>.unmodifiable(
             supportedArgon2idProfiles ?? {1: argon2idParameters},
           ),
       _providedSecureStorage = secureStorage,
       _engagement = engagement,
       _autoRestore = autoRestore;

  @override
  SyncEncryptionState build() {
    _secureStorage = _providedSecureStorage ?? ref.watch(secureStorageProvider);
    if (_autoRestore) {
      _providerEngagement =
          _engagement ?? ref.watch(engagementAnalyticsServiceProvider);
      Future.microtask(() async {
        final outcome = await tryRestoreKey();
        if (outcome.hasUsableKey) {
          AppLogger.instance.event(
            LogEvents.syncEncryptionKeyOk,
            fields: {'step': LogValue.token('auto_restored')},
          );
        }
      });
    }
    return const SyncEncryptionState();
  }

  /// Whether the service is initialized with a key
  bool get isInitialized => state.isInitialized;

  /// Server-authorized format used by context-bound sync writes.
  int get authorizedWriteFormat => _aadWritesEnabled
      ? 3
      : _argon2idWritesEnabled
      ? 2
      : 1;

  /// Whether [data] already uses the current on-server ciphertext format.
  bool isCurrentCiphertext(EncryptedSyncData data) {
    if (_aadWritesEnabled) {
      return data.encryptedContent.startsWith(_v3CiphertextPrefix);
    }
    if (_argon2idWritesEnabled) {
      return data.encryptedContent.startsWith(_v2CiphertextPrefix);
    }
    return !_hasVersionPrefix(data.encryptedContent);
  }

  /// Applies the server-owned mixed-version rollout gate for new writes.
  ///
  /// The fail-safe default is legacy PBKDF2 ciphertext so older clients never
  /// receive data they cannot decrypt. Reads accept every supported format.
  void setArgon2idWritesEnabled(bool enabled) {
    _argon2idWritesEnabled = enabled;
    if (!enabled) _aadWritesEnabled = false;
  }

  /// Applies the independent server-owned AAD/v3 write authorization.
  void setAadWritesEnabled(bool enabled) {
    if (enabled && !_argon2idWritesEnabled) {
      throw const SyncEncryptionException(
        'AAD sync writes require Argon2id write authorization',
      );
    }
    _aadWritesEnabled = enabled;
  }

  @visibleForTesting
  bool get argon2idWritesEnabled => _argon2idWritesEnabled;

  @visibleForTesting
  bool get aadWritesEnabled => _aadWritesEnabled;

  /// Get the salt (for storing on server)
  Uint8List? get salt => state.salt;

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

  /// Local retry identity for the actual keys, never exported to diagnostics.
  /// Including both keys detects repairs that keep the same public KDF salt.
  Future<String> downloadRecoveryKeyRef() async {
    final snapshot = state;
    final current = snapshot._key;
    if (current == null) return 'locked';
    final currentBytes = await current.extractBytes();
    final legacyBytes =
        await snapshot._legacyKey?.extractBytes() ?? const <int>[];
    final digest = await Sha256().hash([
      ...utf8.encode('attachment-download-recovery:v1:'),
      ...currentBytes,
      ...legacyBytes,
    ]);
    return base64UrlEncode(digest.bytes);
  }

  /// Initialize encryption with user passphrase
  ///
  /// Call this after user authentication with their encryption passphrase.
  /// The derived key is cached in memory and persisted to secure storage.
  Future<void> initializeWithPassphrase(
    String passphrase,
    Uint8List salt, {
    Future<void> Function(SecureStorageService)? checkWrite,
  }) async {
    final generation = ++_keyAcquisitionGeneration;
    AppLogger.instance.event(
      LogEvents.syncEncryptionKeyStarted,
      fields: {
        'step': LogValue.token('initialize_existing'),
        'saltByteCount': LogValue.count(salt.length),
      },
    );
    await _acquireKeys(passphrase, salt, generation, checkWrite: checkWrite);
  }

  /// Derives and publishes keys in memory only. Secure storage stays untouched
  /// until [persistVerifiedKeys] runs after the verifier accepted the keys.
  Future<void> stageCandidateWithPassphrase(String passphrase, Uint8List salt) {
    final generation = ++_keyAcquisitionGeneration;
    return _acquireKeys(passphrase, salt, generation, persist: false);
  }

  /// Persists the published in-memory keys once the verifier accepted them.
  Future<void> persistVerifiedKeys() => _keyStaging._persistVerifiedKeys(
    current: state._key,
    legacy: state._legacyKey,
    salt: state.salt,
    generation: _keyAcquisitionGeneration,
  );

  /// Initialize with a new passphrase (generates new salt)
  ///
  /// Use this when setting up sync for the first time.
  /// Returns the generated salt to be stored on the server.
  Future<Uint8List> initializeNewPassphrase(
    String passphrase, {
    Future<void> Function(SecureStorageService)? checkWrite,
  }) async {
    final generation = ++_keyAcquisitionGeneration;
    AppLogger.instance.event(
      LogEvents.syncEncryptionKeyStarted,
      fields: {'step': LogValue.token('initialize_new')},
    );
    final salt = generateSalt();
    await _acquireKeys(
      passphrase,
      salt,
      generation,
      newPassphrase: true,
      checkWrite: checkWrite,
    );
    return salt;
  }

  Future<void> _acquireKeys(
    String passphrase,
    Uint8List salt,
    int generation, {
    bool newPassphrase = false,
    bool persist = true,
    Future<void> Function(SecureStorageService)? checkWrite,
  }) async {
    final keys = await _keyStaging._deriveKeys(passphrase, salt);
    if (!_isCurrentAcquisition(generation)) return;
    if (persist) {
      await _keyStaging._persistKeys(
        current: keys.current,
        legacy: keys.legacy,
        salt: salt,
        generation: generation,
        checkWrite: checkWrite,
      );
      if (!_isCurrentAcquisition(generation)) return;
    }
    if (checkWrite != null) {
      await serializeSyncKeyMaterialMutation(
        _secureStorage,
        () => checkWrite(_secureStorage),
      );
      if (!_isCurrentAcquisition(generation)) return;
    }
    if (newPassphrase) {
      (_engagement ?? _providerEngagement)?.recordFeatureDetached(
        'sync_enable',
      );
    }
    if (persist) _discardFences[_secureStorage] = null;
    state = SyncEncryptionState(
      key: keys.current,
      legacyKey: keys.legacy,
      salt: salt,
      restoreOutcome: SyncKeyRestoreOutcome.alreadyLoaded,
    );
  }

  /// Verify a passphrase against known salt
  ///
  /// Used to validate passphrase before sync operations.
  Future<bool> verifyPassphrase(String passphrase, Uint8List salt) async {
    try {
      final keys = await _keyStaging._deriveKeys(passphrase, salt);
      await keys.current.extractBytes();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Fixed plaintext for the passphrase verifier. NEVER change this — old
  /// clients expect to decrypt exactly these bytes. If we ever rotate the
  /// scheme, introduce a new constant (e.g. `verify-v2`) and migrate.
  static const String _verifierPlaintext = 'verify-v1';

  /// Encrypt the verifier plaintext with the current key. Call this after
  /// a fresh passphrase has been set up so that future sign-ins on this
  /// or another device can confirm the passphrase by decrypting it back.
  Future<EncryptedSyncData> encryptVerifier({
    SyncCiphertextContext? context,
  }) async {
    if (!isInitialized) {
      throw const SyncEncryptionException(
        'Cannot encrypt verifier — key not initialized.',
      );
    }
    return _encryptBytes(
      Uint8List.fromList(utf8.encode(_verifierPlaintext)),
      context: context,
    );
  }

  /// Try to decrypt a stored verifier. Returns true only if the plaintext
  /// matches what we expect — wrong passphrase produces an authentication
  /// failure (caught and reported as false), and any tampered ciphertext
  /// likewise fails.
  Future<bool> tryDecryptVerifier(
    EncryptedSyncData verifier, {
    SyncCiphertextContext? context,
  }) async {
    if (!isInitialized) {
      throw const SyncEncryptionException(
        'Cannot decrypt verifier — key not initialized.',
      );
    }
    var verifierFailure = false;
    try {
      final plaintext = await _decryptBytes(verifier, context: context);
      return utf8.decode(plaintext) == _verifierPlaintext;
    } on SyncEncryptionException catch (error) {
      if (error.message.contains('context is required')) rethrow;
      return false;
    } on FormatException {
      // Malformed UTF-8 means the passphrase is wrong. Returning false is the
      // success signal for "passphrase rejected"; no log is needed.
      verifierFailure = true;
    }
    return !verifierFailure;
  }

  /// Clear cached and persisted key material (call on logout).
  ///
  /// Memory clears immediately; the future joins serialized storage deletion.
  /// Deletion failures propagate to the caller.
  Future<void> clearKey({
    Future<void> Function(SecureStorageService)? checkWrite,
  }) {
    final storage = _secureStorage;
    if (checkWrite == null) {
      _clearKeyState();
      return serializeSyncKeyMaterialMutation(
        storage,
        () => _clearPersistedKey(storage),
      );
    }
    return serializeSyncKeyMaterialMutation(storage, () async {
      await checkWrite(storage);
      _clearKeyState();
      await _clearPersistedKey(
        storage,
        guardedDelete: (key) async {
          await checkWrite(storage);
          await storage.delete(key);
        },
      );
    });
  }

  bool get _mounted => ref.mounted;

  void _clearKeyState([SyncKeyRestoreOutcome? outcome]) {
    ++_keyAcquisitionGeneration;
    AppLogger.instance.event(
      LogEvents.syncEncryptionKeyStarted,
      fields: {'step': LogValue.token('clear_cached')},
    );
    _argon2idWritesEnabled = false;
    _aadWritesEnabled = false;
    state = SyncEncryptionState(
      restoreOutcome: outcome ?? SyncKeyRestoreOutcome.materialAbsent,
    );
  }

  bool _isCurrentAcquisition(int generation) {
    if (ref.mounted && generation == _keyAcquisitionGeneration) return true;
    AppLogger.instance.event(
      LogEvents.syncEncryptionKeyDegraded,
      fields: {'step': LogValue.token('acquisition_superseded')},
    );
    return false;
  }

  SyncKeyRestoreOutcome get _supersededRestoreOutcome => ref.mounted
      ? state.restoreOutcome ?? SyncKeyRestoreOutcome.materialAbsent
      : SyncKeyRestoreOutcome.disposed;

  /// Removes every locally persisted copy of the legacy PBKDF2-derived key.
  ///
  /// Call only after the server has atomically committed ciphertext epoch 2.
  /// The compatibility field is overwritten before deletion so an interrupted
  /// secure-storage delete cannot leave the PBKDF2 key recoverable.
  Future<void> retireLegacyKey() async {
    final current = state._key;
    final salt = state.salt;
    if (current == null || salt == null) {
      throw const SyncEncryptionException(
        'Cannot retire legacy key before encryption is initialized',
      );
    }

    await serializeSyncKeyMaterialMutation(_secureStorage, () async {
      try {
        final currentBytes = Uint8List.fromList(await current.extractBytes());
        if (currentBytes.length != _keyLength ||
            (salt.length != _legacySaltLength && salt.length != _saltLength)) {
          throw const SyncEncryptionException('Invalid current key material');
        }

        await _secureStorage.write(
          _storageKeyV2KeyMaterial,
          jsonEncode({
            'version': _currentOnlyKeyMaterialVersion,
            'kdf': 'ARGON2ID',
            'kdf_version': 1,
            'memory_kib': argon2idParameters.memoryKiB,
            'iterations': argon2idParameters.iterations,
            'parallelism': argon2idParameters.parallelism,
            'key_length': argon2idParameters.keyLengthBytes,
            'salt': base64Encode(salt),
            'current_key': base64Encode(currentBytes),
          }),
        );
        await _secureStorage.write(
          _storageKeyDerivedKey,
          base64Encode(currentBytes),
        );
        await _secureStorage.write(_storageKeySalt, base64Encode(salt));
        try {
          await _secureStorage.delete(_storageKeyDerivedKey);
          await _secureStorage.delete(_storageKeySalt);
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.syncEncryptionKeyDegraded,
            fields: {'step': LogValue.token('compatibility_cleanup')},
            error: error,
          );
        }
        if (state._key == current && state.salt == salt) {
          state = SyncEncryptionState(
            key: current,
            salt: salt,
            restoreOutcome: state.restoreOutcome,
          );
        }
        AppLogger.instance.event(
          LogEvents.syncEncryptionKeyOk,
          fields: {'step': LogValue.token('legacy_retired')},
        );
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.syncEncryptionKeyFailed,
          fields: {'step': LogValue.token('legacy_retire')},
          error: error,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
        if (error is SyncEncryptionException) rethrow;
        throw SyncEncryptionException(
          'Failed to retire legacy sync key material',
          error,
        );
      }
    });
  }

  /// Clears both current and legacy persisted key formats from secure storage.
  Future<void> _clearPersistedKey(
    SecureStorageService storage, {
    Future<void> Function(String)? guardedDelete,
  }) async {
    final delete = guardedDelete ?? storage.delete;
    try {
      await delete(_storageKeyV2KeyMaterial);
      await delete(_storageKeyDerivedKey);
      await delete(_storageKeySalt);
      AppLogger.instance.event(
        LogEvents.syncEncryptionKeyTrace,
        fields: {'step': LogValue.token('persisted_cleared')},
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncEncryptionKeyFailed,
        fields: {'step': LogValue.token('persisted_clear')},
        error: guardedDelete == null ? error : error.runtimeType,
        stackTrace: stackTrace,
        localErrorDetail: guardedDelete == null,
      );
      rethrow;
    }
  }

  /// Try to restore the encryption key from secure storage
  ///
  /// Call this on app startup to restore encryption state without requiring
  /// the user to re-enter their passphrase.
  ///
  /// Returns the specific restore outcome so callers can distinguish missing
  /// material, corruption, provider disposal, and operational failure.
  Future<SyncKeyRestoreOutcome> tryRestoreKey() async {
    final generation = _keyAcquisitionGeneration;
    // Join earlier storage mutations, including a pending clear, before reads.
    // Awaiting also yields out of widget/provider build traversal so Riverpod
    // never observes a notifier mutation during that traversal.
    final namespace = mutationNamespaceOf(_secureStorage);
    await (_keyMaterialMutationTails[namespace] ?? Future<void>.value());
    if (!_isCurrentAcquisition(generation)) return _supersededRestoreOutcome;
    if (_discardFences[_secureStorage] == true) {
      return SyncKeyRestoreOutcome.failed;
    }
    if (state.isInitialized) {
      AppLogger.instance.event(
        LogEvents.syncEncryptionKeyTrace,
        fields: {'step': LogValue.token('restore_already_loaded')},
      );
      _recordRestoreOutcome(SyncKeyRestoreOutcome.alreadyLoaded);
      return SyncKeyRestoreOutcome.alreadyLoaded;
    }

    try {
      final encodedV2 = await _secureStorage.read(_storageKeyV2KeyMaterial);
      if (!_isCurrentAcquisition(generation)) return _supersededRestoreOutcome;
      final ({Uint8List current, Uint8List? legacy, Uint8List salt}) material;
      if (encodedV2 != null) {
        final decoded = SyncKeyMaterialCodec.decode(
          encodedV2,
          supportedProfiles: _supportedArgon2idProfiles,
        );
        if (decoded == null) {
          AppLogger.instance.event(
            LogEvents.syncEncryptionKeyDegraded,
            fields: {'step': LogValue.token('restore_invalid')},
          );
          _recordRestoreOutcome(SyncKeyRestoreOutcome.materialUnusable);
          return SyncKeyRestoreOutcome.materialUnusable;
        }
        material = decoded;
      } else {
        final legacyBase64 = await _secureStorage.read(_storageKeyDerivedKey);
        final saltBase64 = await _secureStorage.read(_storageKeySalt);
        if (!_isCurrentAcquisition(generation)) {
          return _supersededRestoreOutcome;
        }
        if (legacyBase64 == null || saltBase64 == null) {
          AppLogger.instance.event(
            LogEvents.syncEncryptionKeyTrace,
            fields: {'step': LogValue.token('restore_missing')},
          );
          _recordRestoreOutcome(SyncKeyRestoreOutcome.materialAbsent);
          return SyncKeyRestoreOutcome.materialAbsent;
        }
        final legacy = Uint8List.fromList(base64Decode(legacyBase64));
        final salt = Uint8List.fromList(base64Decode(saltBase64));
        if (legacy.length != _keyLength ||
            (salt.length != _legacySaltLength && salt.length != _saltLength)) {
          AppLogger.instance.event(
            LogEvents.syncEncryptionKeyDegraded,
            fields: {'step': LogValue.token('restore_legacy_invalid')},
          );
          _recordRestoreOutcome(SyncKeyRestoreOutcome.materialUnusable);
          return SyncKeyRestoreOutcome.materialUnusable;
        }
        final current = await crypto_isolate.deriveArgon2idKeyInBackground(
          secret: legacy,
          salt: salt,
          parameters: argon2idParameters,
        );
        if (!_isCurrentAcquisition(generation)) {
          return _supersededRestoreOutcome;
        }
        material = (current: current, legacy: legacy, salt: salt);
        await _keyStaging._persistKeys(
          current: SecretKey(current),
          legacy: SecretKey(legacy),
          salt: salt,
          generation: generation,
        );
      }

      if (!_isCurrentAcquisition(generation)) return _supersededRestoreOutcome;
      state = SyncEncryptionState(
        key: SecretKey(material.current),
        legacyKey: material.legacy == null ? null : SecretKey(material.legacy!),
        salt: material.salt,
        restoreOutcome: SyncKeyRestoreOutcome.restored,
      );
      AppLogger.instance.event(
        LogEvents.syncEncryptionKeyOk,
        fields: {'step': LogValue.token('restored')},
      );
      return SyncKeyRestoreOutcome.restored;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncEncryptionKeyFailed,
        fields: {'step': LogValue.token('restore')},
        error: error,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      if (!_isCurrentAcquisition(generation)) return _supersededRestoreOutcome;
      _recordRestoreOutcome(SyncKeyRestoreOutcome.failed);
      return SyncKeyRestoreOutcome.failed;
    }
  }

  void _recordRestoreOutcome(SyncKeyRestoreOutcome outcome) {
    if (!ref.mounted) return;
    state = SyncEncryptionState(
      key: state._key,
      legacyKey: state._legacyKey,
      salt: state.salt,
      restoreOutcome: outcome,
    );
  }

  /// Encrypt raw bytes
  Future<EncryptedSyncData> _encryptBytes(
    Uint8List data, {
    SyncCiphertextContext? context,
  }) async {
    if (!state.isInitialized) {
      throw const SyncEncryptionException(
        'Encryption not initialized. Call initializeWithPassphrase first.',
      );
    }

    final nonce = _generateNonce();

    final secretBox = await _aesGcm.encrypt(
      data,
      secretKey: _writeKey,
      nonce: nonce,
      aad: _associatedDataForWrite(context),
    );

    // Combine ciphertext + MAC
    final combined = Uint8List(
      secretBox.cipherText.length + secretBox.mac.bytes.length,
    );
    combined.setRange(0, secretBox.cipherText.length, secretBox.cipherText);
    combined.setRange(
      secretBox.cipherText.length,
      combined.length,
      secretBox.mac.bytes,
    );

    return EncryptedSyncData(
      encryptedContent: _encodeWrittenCiphertext(combined, context),
      nonce: base64Encode(nonce),
    );
  }

  /// Decrypt raw bytes
  Future<Uint8List> _decryptBytes(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async {
    if (!state.isInitialized) {
      throw const SyncEncryptionException(
        'Encryption not initialized. Call initializeWithPassphrase first.',
      );
    }

    try {
      final decoded = _decodeCiphertext(data, context: context);
      final ciphertext = decoded.combined.sublist(
        0,
        decoded.combined.length - 16,
      );
      final mac = decoded.combined.sublist(decoded.combined.length - 16);
      final secretBox = SecretBox(
        ciphertext,
        nonce: decoded.nonce,
        mac: Mac(mac),
      );
      final decrypted = await _aesGcm.decrypt(
        secretBox,
        secretKey: decoded.key,
        aad: decoded.associatedData,
      );
      return Uint8List.fromList(decrypted);
    } on SecretBoxAuthenticationError {
      throw const SyncEncryptionException(
        'Decryption failed: invalid passphrase or corrupted data',
      );
    } catch (error) {
      if (error is SyncEncryptionException) rethrow;
      throw SyncEncryptionException('Decryption failed', error);
    }
  }

  /// Encrypt raw bytes in a background isolate
  ///
  /// Used for large payloads to prevent ANR on Android.
  Future<EncryptedSyncData> _encryptBytesInBackground(
    Uint8List data, {
    SyncCiphertextContext? context,
  }) async {
    if (!state.isInitialized) {
      throw const SyncEncryptionException(
        'Encryption not initialized. Call initializeWithPassphrase first.',
      );
    }

    final nonce = _generateNonce();
    final keyBytes = await _writeKey.extractBytes();

    final result = await crypto_isolate.encryptInBackground(
      data: data,
      keyBytes: Uint8List.fromList(keyBytes),
      nonce: nonce,
      associatedData: _associatedDataForWrite(context),
    );

    final combined = Uint8List(result.ciphertext.length + result.mac.length);
    combined.setRange(0, result.ciphertext.length, result.ciphertext);
    combined.setRange(result.ciphertext.length, combined.length, result.mac);

    return EncryptedSyncData(
      encryptedContent: _encodeWrittenCiphertext(combined, context),
      nonce: base64Encode(nonce),
    );
  }

  /// Decrypt raw bytes in a background isolate
  ///
  /// Used for large payloads to prevent ANR on Android.
  Future<Uint8List> _decryptBytesInBackground(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async {
    if (!state.isInitialized) {
      throw const SyncEncryptionException(
        'Encryption not initialized. Call initializeWithPassphrase first.',
      );
    }

    final decoded = _decodeCiphertext(data, context: context);
    final ciphertext = decoded.combined.sublist(
      0,
      decoded.combined.length - 16,
    );
    final mac = decoded.combined.sublist(decoded.combined.length - 16);
    final keyBytes = await decoded.key.extractBytes();

    try {
      return await crypto_isolate.decryptInBackground(
        ciphertext: ciphertext,
        mac: Uint8List.fromList(mac),
        keyBytes: Uint8List.fromList(keyBytes),
        nonce: decoded.nonce,
        associatedData: decoded.associatedData,
      );
    } on SecretBoxAuthenticationError {
      throw const SyncEncryptionException(
        'Decryption failed: invalid passphrase or corrupted data',
      );
    }
  }

  ({
    Uint8List combined,
    Uint8List nonce,
    SecretKey key,
    Uint8List associatedData,
  })
  _decodeCiphertext(EncryptedSyncData data, {SyncCiphertextContext? context}) {
    try {
      final String encoded;
      final SecretKey key;
      final Uint8List associatedData;
      if (data.encryptedContent.startsWith(_v3CiphertextPrefix)) {
        if (context == null) {
          throw const SyncEncryptionException(
            'Sync ciphertext context is required for v3 decryption',
          );
        }
        encoded = data.encryptedContent.substring(_v3CiphertextPrefix.length);
        key = state._key!;
        associatedData = context.canonicalBytes;
      } else if (data.encryptedContent.startsWith(_v2CiphertextPrefix)) {
        encoded = data.encryptedContent.substring(_v2CiphertextPrefix.length);
        key = state._key!;
        associatedData = Uint8List(0);
      } else {
        final separator = data.encryptedContent.indexOf(':');
        if (separator > 0 && separator < 8) {
          throw const SyncEncryptionException(
            'Unsupported sync ciphertext version',
          );
        }
        encoded = data.encryptedContent;
        key =
            state._legacyKey ??
            (throw const SyncEncryptionException(
              'Legacy sync ciphertext is unavailable after migration',
            ));
        associatedData = Uint8List(0);
      }
      final combined = Uint8List.fromList(base64Decode(encoded));
      final nonce = Uint8List.fromList(base64Decode(data.nonce));
      if (combined.length < 16 || nonce.length != _nonceLength) {
        throw const SyncEncryptionException('Encrypted data is malformed');
      }
      return (
        combined: combined,
        nonce: nonce,
        key: key,
        associatedData: associatedData,
      );
    } on SyncEncryptionException {
      rethrow;
    } catch (error) {
      throw SyncEncryptionException('Encrypted data is malformed', error);
    }
  }

  /// The smallest block size that fits; very large data gets no extra padding.
  static int _blockFor(int bytes) =>
      _blockSizes.firstWhere((size) => size >= bytes, orElse: () => bytes);

  /// Length of the text that [encryptJson] makes of [data]: version prefix (3)
  /// and base64 of the padded bytes (header 8) with their GCM tag (16).
  static int encryptedLength(Map<String, dynamic> data) =>
      3 + (_blockFor(8 + utf8.encode(jsonEncode(data)).length) + 18) ~/ 3 * 4;

  /// Encrypt a JSON object with padding for security
  ///
  /// Adds random padding to hide the actual message size from traffic analysis.
  /// Padded format: [magic(4)] [length(4)] [data(N)] [random padding]
  /// Uses background isolate for payloads > 64KB to prevent ANR.
  Future<EncryptedSyncData> encryptJson(
    Map<String, dynamic> data, {
    SyncCiphertextContext? context,
  }) async {
    final jsonString = jsonEncode(data);
    final bytes = utf8.encode(jsonString);
    final paddedBytes = _padToBlock(Uint8List.fromList(bytes));
    if (crypto_isolate.shouldUseIsolate(paddedBytes.length)) {
      return _encryptBytesInBackground(paddedBytes, context: context);
    }
    return _encryptBytes(paddedBytes, context: context);
  }

  /// Decrypt a JSON object, removing padding if present
  ///
  /// Backwards compatible: handles both old (unpadded) and new (padded) formats.
  /// Uses background isolate for payloads > 64KB to prevent ANR.
  Future<Map<String, dynamic>> decryptJson(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async {
    final Uint8List bytes;
    // Approximate decoded size from base64 length
    if (crypto_isolate.shouldUseIsolate(
      data.encryptedContent.length * 3 ~/ 4,
    )) {
      bytes = await _decryptBytesInBackground(data, context: context);
    } else {
      bytes = await _decryptBytes(data, context: context);
    }
    final unpaddedBytes = _unpad(bytes);
    final jsonString = utf8.decode(unpaddedBytes);
    return jsonDecode(jsonString) as Map<String, dynamic>;
  }

  /// Pad data to next block size to hide actual length
  ///
  /// Format: [magic(4)] [length(4)] [original data] [random padding]
  /// - Magic: "PAD1" to identify padded format
  /// - Length: 4 bytes big-endian, original data length
  /// - Data: original unpadded data
  /// - Padding: random bytes to fill to block size
  Uint8List _padToBlock(Uint8List data) {
    // Header size: magic (4) + length (4) = 8 bytes
    const headerSize = 8;
    final totalNeeded = headerSize + data.length;

    final targetSize = _blockFor(totalNeeded);

    // Create padded buffer
    final padded = Uint8List(targetSize);

    // Write magic header "PAD1"
    padded.setRange(0, 4, _paddingMagic);

    // Write original length as 4-byte big-endian
    padded[4] = (data.length >> 24) & 0xFF;
    padded[5] = (data.length >> 16) & 0xFF;
    padded[6] = (data.length >> 8) & 0xFF;
    padded[7] = data.length & 0xFF;

    // Write original data
    padded.setRange(8, 8 + data.length, data);

    // Random padding prevents equal-length payloads from sharing a patterned
    // plaintext suffix before authenticated encryption.
    for (var i = 8 + data.length; i < targetSize; i++) {
      padded[i] = _paddingRandom.nextInt(256);
    }

    return padded;
  }

  @visibleForTesting
  Uint8List padForTesting(Uint8List data) => _padToBlock(data);

  /// Remove padding and extract original data
  ///
  /// Backwards compatible: if no magic header, assume old unpadded format.
  Uint8List _unpad(Uint8List data) {
    // Check for magic header "PAD1"
    if (data.length >= 8 &&
        data[0] == _paddingMagic[0] &&
        data[1] == _paddingMagic[1] &&
        data[2] == _paddingMagic[2] &&
        data[3] == _paddingMagic[3]) {
      // New padded format - extract original data
      final originalLength =
          (data[4] << 24) | (data[5] << 16) | (data[6] << 8) | data[7];

      if (originalLength < 0 || originalLength > data.length - 8) {
        throw const SyncEncryptionException(
          'Invalid padding: length exceeds available data',
        );
      }

      return data.sublist(8, 8 + originalLength);
    }

    // Old format (no padding) - return as-is for backwards compatibility
    return data;
  }

  /// Encrypt a Message for sync
  ///
  /// Extracts syncable fields and encrypts them.
  /// [citations] is an optional list of Citation objects to include in the sync.
  Future<EncryptedSyncData> encryptMessage(
    Message message, {
    SyncCiphertextContext? context,
    List<Citation>? citations,
  }) async {
    final data = {
      'content': message.content,
      'thinking_content': message.thinkingContent,
      'role': message.role.name,
      'status': message.status.name,
      'created_at': message.createdAt.toUtc().toIso8601String(),
      'model_id': message.modelId,
      'token_count': message.tokenCount,
      'prompt_tokens': message.promptTokens,
      'completion_tokens': message.completionTokens,
      'generation_id': message.generationId,
      'cost': message.cost,
      'web_search_used': message.webSearchUsed,
      'search_cost': message.searchCost,
      'tool_calls': message.toolCalls,
      'tool_call_id': message.toolCallId,
      'request_metadata': portableMessageRequestMetadata(
        message.requestMetadata,
      ),
      // Include citations for web search messages
      if (citations != null && citations.isNotEmpty)
        'citations': citations
            .map(
              (c) => {
                'url': c.url,
                'title': c.title,
                'snippet': c.snippet,
                'start_index': c.startIndex,
                'end_index': c.endIndex,
                'citation_index': c.citationIndex,
              },
            )
            .toList(),
    };
    return encryptJson(data, context: context);
  }

  /// Decrypt a Message from sync
  ///
  /// Returns the decrypted data as a map (caller converts to Message).
  Future<Map<String, dynamic>> decryptMessage(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async {
    final decoded = await decryptJson(data, context: context);
    final metadata = decoded['request_metadata'];
    if (metadata is String) {
      decoded['request_metadata'] = portableMessageRequestMetadata(metadata);
    }
    return decoded;
  }

  /// Encrypt a Conversation for sync
  /// [folderSyncId] is the syncId of the folder (if conversation is in a folder)
  Future<EncryptedSyncData> encryptConversation(
    Conversation conversation, {
    SyncCiphertextContext? context,
    String? folderSyncId,
    String? systemPromptName,
    String? systemPromptSyncId,
  }) async {
    final data = {
      'title': conversation.title,
      'emoji': conversation.emoji,
      'created_at': conversation.createdAt.toUtc().toIso8601String(),
      'updated_at': conversation.updatedAt.toUtc().toIso8601String(),
      'last_read_at': conversation.lastReadAt?.toUtc().toIso8601String(),
      'is_bookmarked': conversation.isBookmarked,
      'model_id': conversation.modelId,
      'provider_id': conversation.providerId,
      'agent_settings': conversation.agentSettings,
      'is_agentic': conversation.isAgentic,
      'folder_sync_id':
          folderSyncId, // References folder by syncId, not local id
      'system_prompt_name': ?systemPromptName,
      // No persona is sent as an explicit null sync id so clearing one reaches
      // other devices; a persona without an identity yet goes by name only.
      if (systemPromptName == null || systemPromptSyncId != null)
        'system_prompt_sync_id': systemPromptSyncId,
    };
    return encryptJson(data, context: context);
  }

  /// Decrypt a Conversation from sync
  Future<Map<String, dynamic>> decryptConversation(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async {
    return decryptJson(data, context: context);
  }

  /// Encrypt attachment metadata
  Future<EncryptedSyncData> encryptAttachmentMetadata({
    SyncCiphertextContext? context,
    required String fileName,
    required String type,
    required int fileSize,
    String? mimeType,
  }) async {
    final data = {
      'file_name': fileName,
      'type': type,
      'file_size': fileSize,
      'mime_type': mimeType,
    };
    return encryptJson(data, context: context);
  }

  /// Decrypt attachment metadata
  Future<Map<String, dynamic>> decryptAttachmentMetadata(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async {
    return decryptJson(data, context: context);
  }

  /// Encrypt raw file data (for attachments)
  ///
  /// Uses background isolate for large files (>64KB) to prevent UI blocking.
  Future<EncryptedSyncData> encryptAttachmentData(
    Uint8List fileData, {
    SyncCiphertextContext? context,
  }) async {
    if (!state.isInitialized) {
      throw const SyncEncryptionException(
        'Encryption not initialized. Call initializeWithPassphrase first.',
      );
    }

    final nonce = _generateNonce();
    final keyBytes = await _writeKey.extractBytes();

    // Use isolate for large attachments to prevent UI jank
    if (crypto_isolate.shouldUseIsolate(fileData.length)) {
      AppLogger.instance.event(
        LogEvents.syncCryptoTransformTrace,
        fields: {
          'operation': LogValue.token('encrypt_attachment'),
          'byteCount': LogValue.count(fileData.length),
          'execution': LogValue.token('isolate'),
        },
      );
      final result = await crypto_isolate.encryptInBackground(
        data: fileData,
        keyBytes: Uint8List.fromList(keyBytes),
        nonce: nonce,
        associatedData: _associatedDataForWrite(context),
      );

      final combined = Uint8List(result.ciphertext.length + result.mac.length);
      combined.setRange(0, result.ciphertext.length, result.ciphertext);
      combined.setRange(result.ciphertext.length, combined.length, result.mac);

      return EncryptedSyncData(
        encryptedContent: _encodeWrittenCiphertext(combined, context),
        nonce: base64Encode(nonce),
      );
    }

    // For small files, use main thread (faster due to no isolate overhead)
    return _encryptBytes(fileData, context: context);
  }

  /// Decrypt raw file data (for attachments)
  ///
  /// Uses background isolate for large files (>64KB) to prevent UI blocking.
  Future<Uint8List> decryptAttachmentData(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async {
    if (!state.isInitialized) {
      throw const SyncEncryptionException(
        'Encryption not initialized. Call initializeWithPassphrase first.',
      );
    }

    final decoded = _decodeCiphertext(data, context: context);
    if (crypto_isolate.shouldUseIsolate(decoded.combined.length)) {
      AppLogger.instance.event(
        LogEvents.syncCryptoTransformTrace,
        fields: {
          'operation': LogValue.token('decrypt_attachment'),
          'byteCount': LogValue.count(decoded.combined.length),
          'execution': LogValue.token('isolate'),
        },
      );
      final ciphertext = decoded.combined.sublist(
        0,
        decoded.combined.length - 16,
      );
      final mac = decoded.combined.sublist(decoded.combined.length - 16);
      final keyBytes = await decoded.key.extractBytes();

      try {
        return await crypto_isolate.decryptInBackground(
          ciphertext: ciphertext,
          mac: Uint8List.fromList(mac),
          keyBytes: Uint8List.fromList(keyBytes),
          nonce: decoded.nonce,
          associatedData: decoded.associatedData,
        );
      } on SecretBoxAuthenticationError {
        throw const SyncEncryptionException(
          'Decryption failed: invalid passphrase or corrupted data',
        );
      }
    }

    return _decryptBytes(data, context: context);
  }

  /// Encrypt a Folder for sync
  Future<EncryptedSyncData> encryptFolder(
    Folder folder, {
    SyncCiphertextContext? context,
  }) async {
    final data = {
      'name': folder.name,
      'icon': folder.icon,
      'created_at': folder.createdAt.toUtc().toIso8601String(),
      'updated_at': folder.updatedAt.toUtc().toIso8601String(),
    };
    return encryptJson(data, context: context);
  }

  /// Decrypt a Folder from sync
  Future<Map<String, dynamic>> decryptFolder(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async {
    return decryptJson(data, context: context);
  }

  /// Encrypt a ToolData record for sync
  Future<EncryptedSyncData> encryptToolData(
    ToolDataData toolData, {
    SyncCiphertextContext? context,
  }) async {
    final data = {
      'category': toolData.category,
      'data': toolData.data,
      if (toolData.tags != null) 'tags': toolData.tags,
      'created_at': toolData.createdAt.toUtc().toIso8601String(),
      'updated_at': toolData.updatedAt.toUtc().toIso8601String(),
    };
    return encryptJson(data, context: context);
  }

  /// Decrypt a ToolData record from sync
  Future<Map<String, dynamic>> decryptToolData(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async {
    return decryptJson(data, context: context);
  }

  /// Encrypt an AgentMemory record for sync.
  ///
  /// Mirrors [encryptToolData]: every user-content field goes into the
  /// encrypted payload. Routing fields (user_id/sync_id/revision and the
  /// plaintext conversation_sync_id/project_sync_id columns) live outside the
  /// blob and are set by the push pipeline. Local-only FK provenance
  /// (sourceAgentRunId / sourceProjectFileId / sourceWorkspaceFileId) is
  /// intentionally excluded — those reference device-local rows that other
  /// devices cannot resolve.
  Future<EncryptedSyncData> encryptAgentMemory(
    AgentMemory memory, {
    SyncCiphertextContext? context,
  }) async {
    final data = {
      'memory_uuid': memory.memoryUuid,
      'type': memory.type.name,
      'title': memory.title,
      'summary': memory.summary,
      'details_json': memory.detailsJson,
      'scope': memory.scope.name,
      'source_kind': memory.sourceKind.name,
      'source_label': memory.sourceLabel,
      'provenance_json': memory.provenanceJson,
      'confidence': memory.confidence,
      'confidence_reason': memory.confidenceReason,
      'is_user_visible': memory.isUserVisible,
      'include_in_hydration': memory.includeInHydration,
      'status': memory.status.name,
      'created_at': memory.createdAt.toUtc().toIso8601String(),
      'updated_at': memory.updatedAt.toUtc().toIso8601String(),
      'deleted_at': memory.deletedAt?.toUtc().toIso8601String(),
      'created_by': memory.createdBy,
      'updated_by': memory.updatedBy,
      'deleted_by': memory.deletedBy,
    };
    return encryptJson(data, context: context);
  }

  /// Decrypt an AgentMemory record from sync
  Future<Map<String, dynamic>> decryptAgentMemory(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async {
    return decryptJson(data, context: context);
  }

  /// Encrypt a terminal AgentRun and its ordered timeline for sync.
  Future<EncryptedSyncData> encryptAgentRun(
    AgentRun run,
    List<AgentRunStep> steps, {
    String? conversationSyncId,
    String? assistantMessageSyncId,
    String? parentRunSyncId,
    SyncCiphertextContext? context,
  }) async {
    final encodedSteps =
        steps
            .toList(growable: false)
            .map(
              (step) => <String, dynamic>{
                'step_index': step.stepIndex,
                'title': step.title,
                'detail': step.detail,
                'capability': step.capability,
                'status': step.status.name,
                'input_json': _truncateAgentRunStepJson(step.inputJson),
                'output_json': _truncateAgentRunStepJson(step.outputJson),
                'error_message': step.errorMessage,
                'started_at': step.startedAt?.toUtc().toIso8601String(),
                'completed_at': step.completedAt?.toUtc().toIso8601String(),
              },
            )
            .toList(growable: false)
          ..sort(
            (a, b) =>
                (a['step_index'] as int).compareTo(b['step_index'] as int),
          );
    _degradeOversizeAgentRunSteps(encodedSteps);

    return encryptJson({
      'title': run.title,
      'query': run.query,
      'run_type': run.runType,
      'status': run.status.name,
      'result_markdown': run.resultMarkdown,
      'error_message': run.errorMessage,
      'metadata': run.metadata,
      'created_at': run.createdAt.toUtc().toIso8601String(),
      'updated_at': run.updatedAt.toUtc().toIso8601String(),
      'completed_at': run.completedAt?.toUtc().toIso8601String(),
      'parent_run_sync_id': parentRunSyncId,
      'conversation_sync_id': conversationSyncId,
      'assistant_message_sync_id': assistantMessageSyncId,
      'steps': encodedSteps,
    }, context: context);
  }

  /// Decrypt an AgentRun record and its embedded timeline from sync.
  Future<Map<String, dynamic>> decryptAgentRun(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) {
    return decryptJson(data, context: context);
  }

  static const int _agentRunStepJsonMaxBytes = 16 * 1024;
  static const int _agentRunStepsMaxBytes = 1024 * 1024;

  String? _truncateAgentRunStepJson(String? value) {
    if (value == null ||
        utf8.encode(value).length <= _agentRunStepJsonMaxBytes) {
      return value;
    }

    const markerOverhead = 64;
    const previewBudget = _agentRunStepJsonMaxBytes - markerOverhead;
    final bytes = utf8.encode(value);
    var preview = utf8.decode(
      bytes.sublist(0, min(previewBudget, bytes.length)),
      allowMalformed: true,
    );
    var encoded = jsonEncode({'preview': preview, 'truncated': true});
    while (utf8.encode(encoded).length > _agentRunStepJsonMaxBytes &&
        preview.isNotEmpty) {
      preview = preview.substring(0, max(0, preview.length - markerOverhead));
      encoded = jsonEncode({'preview': preview, 'truncated': true});
    }
    return encoded;
  }

  void _degradeOversizeAgentRunSteps(List<Map<String, dynamic>> steps) {
    var encodedSize = utf8.encode(jsonEncode(steps)).length;
    if (encodedSize <= _agentRunStepsMaxBytes) return;

    for (final step in steps) {
      step['input_json'] = null;
      step['output_json'] = null;
      encodedSize = utf8.encode(jsonEncode(steps)).length;
      if (encodedSize <= _agentRunStepsMaxBytes) return;
    }
  }

  /// Encrypt API keys for sync
  /// Takes a map of provider -> api_key and encrypts it
  Future<EncryptedSyncData> encryptApiKeys(
    Map<String, String> apiKeys, {
    SyncCiphertextContext? context,
  }) async {
    final data = {
      'keys': apiKeys,
      'synced_at': DateTime.now().toUtc().toIso8601String(),
    };
    return encryptJson(data, context: context);
  }

  /// Decrypt API keys from sync
  /// Returns a map of provider -> api_key
  Future<Map<String, String>> decryptApiKeys(
    EncryptedSyncData data, {
    SyncCiphertextContext? context,
  }) async {
    final json = await decryptJson(data, context: context);
    final keys = json['keys'] as Map<String, dynamic>?;
    if (keys == null) return {};
    return keys.map((k, v) => MapEntry(k, v.toString()));
  }

  SecretKey get _writeKey {
    if (_argon2idWritesEnabled) return state._key!;
    return state._legacyKey ??
        (throw const SyncEncryptionException(
          'Legacy sync writes are unavailable after migration',
        ));
  }

  Uint8List _associatedDataForWrite(SyncCiphertextContext? context) {
    if (_aadWritesEnabled && context != null) return context.canonicalBytes;
    return Uint8List(0);
  }

  bool _hasVersionPrefix(String ciphertext) {
    final separator = ciphertext.indexOf(':');
    return separator > 0 && separator < 8;
  }

  String _encodeWrittenCiphertext(
    Uint8List combined,
    SyncCiphertextContext? context,
  ) {
    final encoded = base64Encode(combined);
    if (_aadWritesEnabled && context != null) {
      return '$_v3CiphertextPrefix$encoded';
    }
    if (_argon2idWritesEnabled) return '$_v2CiphertextPrefix$encoded';
    return encoded;
  }
}

/// Whether the encryption state is still bound to the exact storage handle.
bool hasBoundSyncKeyStorage(
  SyncEncryptionService encryption,
  SecureStorageService storage,
) => encryption._mounted && identical(encryption._secureStorage, storage);

/// Persisted key slots used by Settings discard comparison.
const syncKeyMaterialStorageSlots = (
  _storageKeyV2KeyMaterial,
  _storageKeyDerivedKey,
  _storageKeySalt,
);

/// Retire the loaded key and block passive restore of partially discarded slots.
void settleSettingsKeyDiscard(
  SyncEncryptionService encryption,
  SecureStorageService storage, {
  required bool completed,
}) {
  if (!hasBoundSyncKeyStorage(encryption, storage)) return;
  _discardFences[storage] = completed ? null : true;
  if (!completed) encryption._clearKeyState(SyncKeyRestoreOutcome.failed);
}

/// Clear the captured state, joining the queue only on the compatibility path.
Future<void> clearSyncKeyForSettingsDiscard(
  SyncEncryptionService encryption,
  SecureStorageService storage, {
  required Future<void> Function(String) guardedDelete,
  required bool joinQueue,
}) {
  encryption._clearKeyState();
  Future<void> clearSlots() =>
      encryption._clearPersistedKey(storage, guardedDelete: guardedDelete);
  return joinQueue
      ? serializeSyncKeyMaterialMutation(storage, clearSlots)
      : clearSlots();
}

final _discardFences = Expando<bool>();
