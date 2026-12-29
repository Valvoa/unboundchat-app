// SPDX-License-Identifier: MIT
part of 'sync_encryption_service.dart';

const int _currentKdfVersion = SyncKeyMaterialCodec.dualKeyVersion;
const String _storageKeyV2KeyMaterial = 'sync_key_material_v2';
const int _legacyPbkdf2Iterations = SyncKeyMaterialCodec.prehashIterations;
const int _saltLength = SyncKeyMaterialCodec.saltLength;
const int _legacySaltLength = SyncKeyMaterialCodec.legacySaltLength;
const int _keyLength = SyncKeyMaterialCodec.keyLength; // 256 bits

// Storage key for persisted derived encryption key
const String _storageKeyDerivedKey = 'sync_derived_key';

// Storage key for persisted salt
const String _storageKeySalt = 'sync_key_salt';

final class _SyncEncryptionKeyStaging {
  _SyncEncryptionKeyStaging({
    required SecureStorageService Function() readSecureStorage,
    required bool Function(int) isCurrentAcquisition,
    required crypto_isolate.Argon2idParameters Function()
    readArgon2idParameters,
  }) : _readSecureStorage = readSecureStorage,
       _isCurrentAcquisition = isCurrentAcquisition,
       _readArgon2idParameters = readArgon2idParameters;

  final SecureStorageService Function() _readSecureStorage;
  final bool Function(int) _isCurrentAcquisition;
  final crypto_isolate.Argon2idParameters Function() _readArgon2idParameters;

  SecureStorageService get _secureStorage => _readSecureStorage();
  crypto_isolate.Argon2idParameters get argon2idParameters =>
      _readArgon2idParameters();

  Future<({SecretKey current, SecretKey legacy})> _deriveKeys(
    String passphrase,
    Uint8List salt,
  ) async {
    if (salt.length != _legacySaltLength && salt.length != _saltLength) {
      throw const SyncEncryptionException('Invalid encryption salt');
    }
    final legacyBytes = await crypto_isolate.deriveKeyInBackground(
      passphrase: passphrase,
      salt: salt,
      iterations: _legacyPbkdf2Iterations,
      keyLengthBytes: _keyLength,
    );
    final currentBytes = await crypto_isolate.deriveArgon2idKeyInBackground(
      secret: legacyBytes,
      salt: salt,
      parameters: argon2idParameters,
    );
    return (current: SecretKey(currentBytes), legacy: SecretKey(legacyBytes));
  }

  /// Persists published keys that the verifier accepted.
  ///
  /// A published state without a legacy key came from secure storage or from
  /// legacy-key retirement, which wrote its own record; rewriting the dual
  /// record here would bring the retired key back.
  Future<void> _persistVerifiedKeys({
    required SecretKey? current,
    required SecretKey? legacy,
    required Uint8List? salt,
    required int generation,
  }) async {
    if (current == null || salt == null) {
      throw const SyncEncryptionException(
        'Cannot persist sync keys before encryption is initialized',
      );
    }
    if (legacy == null) return;
    await _persistKeys(
      current: current,
      legacy: legacy,
      salt: salt,
      generation: generation,
    );
    if (_isCurrentAcquisition(generation)) {
      _discardFences[_secureStorage] = null;
    }
  }

  /// Persists the authoritative dual-key state in one versioned record.
  Future<void> _persistKeys({
    required SecretKey current,
    required SecretKey legacy,
    required Uint8List salt,
    required int generation,
    Future<void> Function(SecureStorageService)? checkWrite,
  }) {
    final storage = _secureStorage;
    return serializeSyncKeyMaterialMutation(storage, () async {
      if (!_isCurrentAcquisition(generation)) return;
      Future<bool> mayWrite() async {
        if (checkWrite != null) await checkWrite(storage);
        return _isCurrentAcquisition(generation);
      }

      try {
        final currentBytes = await current.extractBytes();
        final legacyBytes = await legacy.extractBytes();
        if (currentBytes.length != _keyLength ||
            legacyBytes.length != _keyLength ||
            (salt.length != _legacySaltLength && salt.length != _saltLength)) {
          throw const SyncEncryptionException('Invalid key material');
        }

        if (!await mayWrite()) return;

        // Commit the authoritative versioned record before attempting the
        // separate downgrade-compatibility fields. A compatibility write must
        // never clobber or invalidate the current key state.
        await storage.write(
          _storageKeyV2KeyMaterial,
          jsonEncode({
            'version': _currentKdfVersion,
            'kdf': 'ARGON2ID',
            'kdf_version': 1,
            'prehash': 'PBKDF2-SHA256',
            'prehash_iterations': _legacyPbkdf2Iterations,
            'memory_kib': argon2idParameters.memoryKiB,
            'iterations': argon2idParameters.iterations,
            'parallelism': argon2idParameters.parallelism,
            'key_length': argon2idParameters.keyLengthBytes,
            'salt': base64Encode(salt),
            'current_key': base64Encode(currentBytes),
            'legacy_key': base64Encode(legacyBytes),
          }),
        );
        if (!await mayWrite()) return;
        try {
          await storage.write(_storageKeyDerivedKey, base64Encode(legacyBytes));
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.syncEncryptionKeyDegraded,
            fields: {'step': LogValue.token('compatibility_update')},
            error: error,
          );
          return;
        }
        if (!await mayWrite()) return;
        try {
          await storage.write(_storageKeySalt, base64Encode(salt));
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.syncEncryptionKeyDegraded,
            fields: {'step': LogValue.token('compatibility_update')},
            error: error,
          );
        }
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.syncEncryptionKeyFailed,
          fields: {'step': LogValue.token('persist')},
          error: error,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
        if (checkWrite != null && error is SyncAuthContextChanged ||
            error is SyncEncryptionException) {
          rethrow;
        }
        throw SyncEncryptionException(
          'Failed to persist sync encryption key material',
          error,
        );
      }
    });
  }
}

final _keyMaterialMutationTails = HashMap<Object, Future<void>>(
  equals: (a, b) => identical(a, b) || (a is String && b is String && a == b),
  hashCode: (key) => key is String ? key.hashCode : identityHashCode(key),
);

/// Orders sync storage mutations in the captured physical namespace.
Future<void> serializeSyncKeyMaterialMutation(
  SecureStorageService storage,
  Future<void> Function() mutation,
) {
  final namespace = mutationNamespaceOf(storage);
  final previous = _keyMaterialMutationTails[namespace] ?? Future<void>.value();
  final operation = previous.then((_) => mutation());
  // Keep the backend operation as the predecessor even if a caller stops
  // waiting for its result.
  late final Future<void> tail;
  tail = operation
      .catchError((Object error, StackTrace _) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.syncKeyMutationTimedOut
              : LogEvents.syncKeyMutationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'sync_encryption_service',
            operation: 'serialize_key_material_mutation',
            category: 'sync',
          ),
        );
      })
      .whenComplete(() {
        if (identical(_keyMaterialMutationTails[namespace], tail)) {
          unawaited(_keyMaterialMutationTails.remove(namespace));
        }
      });
  _keyMaterialMutationTails[namespace] = tail;
  return operation;
}

/// Clears only if the encryption owner still uses the captured physical handle.
Future<bool> clearBoundSyncKey(
  SyncEncryptionService encryption,
  SecureStorageService storage, {
  required bool Function() isCurrent,
}) async {
  bool current() =>
      isCurrent() &&
      encryption._mounted &&
      identical(encryption._secureStorage, storage);
  var cleared = false;
  await serializeSyncKeyMaterialMutation(storage, () async {
    if (!current()) return;
    encryption._clearKeyState();
    await encryption._clearPersistedKey(storage);
    cleared = true;
  });
  return cleared;
}

/// The extra screen cleanup after sign-out belongs exclusively to Guest.
Future<void> clearGuestSyncKey(SyncEncryptionService encryption) async {
  final storage = encryption._secureStorage;
  if (storage.localDataIdentity.isGuest) {
    await clearBoundSyncKey(
      encryption,
      storage,
      isCurrent: () => encryption._mounted,
    );
  }
}
