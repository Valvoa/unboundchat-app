// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart'
    show WindowsOptions;

import '../../core/errors/exceptions.dart';
import '../../features/settings/domain/entities/api_key.dart'
    show normalizeApiKeyInput;
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/departed_account_erasure.dart';
import '../../core/storage/shared_secure_storage.dart';
import '../analytics/engagement_analytics_service.dart';
import '../api/provider_api_key.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'secure_storage_read_cache.dart';
import '../sync/crypto_isolate.dart' as crypto_isolate;

part 'secure_storage_app_lock.dart';
part 'secure_storage_api_keys.dart';

final _mutationNamespaces = Expando<String>();
final _syncIdentityComparisonReads = Expando<bool>();

/// Physical namespace for real handles, with instance identity for mocks.
Object mutationNamespaceOf(SecureStorageService storage) =>
    _mutationNamespaces[storage] ?? storage;

// The anonymous journal is device-scoped and spans the Guest cutover.
Future<void> _pendingAnonymousSetupTail = Future<void>.value();

Future<void> serializePendingAnonymousSetupMutation(
  Future<void> Function() mutation,
) async {
  final previous = _pendingAnonymousSetupTail;
  final settled = Completer<void>();
  _pendingAnonymousSetupTail = settled.future;
  try {
    await previous;
    await mutation();
  } finally {
    settled.complete();
  }
}

/// Whether ordinary backend reads are safe to use for sync comparisons.
bool supportsSyncIdentityComparisonReads(SecureStorageService storage) =>
    _syncIdentityComparisonReads[storage] ?? !Platform.isWindows;

/// Reads the effective value for a comparison after an ordinary sync read.
Future<String?> readSyncIdentityComparison(
  SecureStorageService storage,
  String key, {
  required void Function() requireCurrent,
}) {
  requireCurrent();
  if (_mutationNamespaces[storage] == null ||
      supportsSyncIdentityComparisonReads(storage)) {
    return storage.read(key);
  }
  return storage._readWindowsSyncIdentityComparison(key, requireCurrent);
}

/// Service for securely storing sensitive data like API keys
class SecureStorageService {
  SecureStorageService({
    EngagementAnalyticsService? engagement,
    this.localDataIdentity = const LocalDataIdentity.guest(),
    crypto_isolate.Argon2idParameters argon2idParameters =
        crypto_isolate.argon2idV1Parameters,
    this.currentArgon2idProfileVersion = 1,
    Map<int, crypto_isolate.Argon2idParameters>? supportedArgon2idProfiles,
    bool? syncIdentityComparisonReadsForTesting,
  }) : argon2idParameters = argon2idParameters,
       _supportedArgon2idProfiles = Map.unmodifiable(
         supportedArgon2idProfiles ?? {1: argon2idParameters},
       ),
       _engagement = engagement {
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
    _mutationNamespaces[this] = localDataIdentity.namespace ?? '';
    _syncIdentityComparisonReads[this] = syncIdentityComparisonReadsForTesting;
  }

  final EngagementAnalyticsService? _engagement;
  final LocalDataIdentity localDataIdentity;
  final crypto_isolate.Argon2idParameters argon2idParameters;
  final int currentArgon2idProfileVersion;
  final Map<int, crypto_isolate.Argon2idParameters> _supportedArgon2idProfiles;

  static const _storage = SharedSecureStorage.standard;
  SecureStorageReadCache get _cache =>
      SecureStorageReadCache.forStore(_storage);

  /// Windows retries begin at 100ms and double after each failed attempt.
  static const _maxRetries = 3, _baseDelayMs = 100;

  String _physicalKey(String logicalKey) {
    if (localDataIdentity.isGuest) return logicalKey;
    return 'unboundchat.${localDataIdentity.namespace}.$logicalKey';
  }

  @visibleForTesting
  String physicalKeyForTesting(String logicalKey) => _physicalKey(logicalKey);

  Future<String?> _readLogical(String logicalKey) {
    final key = _physicalKey(logicalKey);
    return _cache.read(key, () => _withRetry(() => _storage.read(key: key)));
  }

  Future<String?> _readWindowsSyncIdentityComparison(
    String logicalKey,
    void Function() requireCurrent,
  ) async {
    final key = _physicalKey(logicalKey);
    // A compatible Windows read can migrate an entry or delete an old copy.
    // Surface backend failures immediately so a retry cannot mask read errors.
    final value = await _runLogical(
      () => _storage.read(key: key, wOptions: WindowsOptions.defaultOptions),
      'Failed to compare sync identity state',
    );
    requireCurrent();
    // With no current value, prove absence in the legacy store as well.
    // The pinned plugin's presence probe does not migrate a legacy entry.
    if (value == null) {
      final present = await _runLogical(
        () => _storage.containsKey(key: key),
        'Failed to determine sync identity presence',
      );
      requireCurrent();
      if (present) {
        throw SecureStorageException('Sync identity comparison is unavailable');
      }
    }
    return value;
  }

  Future<void> _writeLogical(String logicalKey, String value) {
    final key = _physicalKey(logicalKey);
    return _cache.mutate(
      key,
      () => _withRetry(
        () => _storage.write(key: key, value: value),
        before: () => checkSyncStorageWrite(this),
      ),
    );
  }

  Future<void> _deleteLogical(String logicalKey) {
    final key = _physicalKey(logicalKey);
    return _cache.mutate(
      key,
      () => _withRetry(
        () => _storage.delete(key: key),
        before: () => checkSyncStorageDelete(this),
      ),
    );
  }

  static const _codexCredentialKey = 'chatgpt_codex_credentials_v1';

  /// The complete OAuth token pair is one secure-storage value so a refresh
  /// cannot expose a new access token with an already consumed refresh token.
  Future<String?> readCodexCredentials() async {
    try {
      return await _readLogical(_codexCredentialKey);
    } on Object {
      throw SecureStorageException('Failed to read ChatGPT credentials');
    }
  }

  Future<void> writeCodexCredentials(String value) async {
    try {
      await _writeLogical(_codexCredentialKey, value);
    } on Object {
      throw SecureStorageException('Failed to save ChatGPT credentials');
    }
  }

  Future<void> deleteCodexCredentials() async {
    try {
      await _deleteLogical(_codexCredentialKey);
    } on Object {
      throw SecureStorageException('Failed to delete ChatGPT credentials');
    }
  }

  /// Retries transient Windows credential storage failures with backoff.
  static Future<T> _withRetry<T>(
    Future<T> Function() operation, {
    void Function()? before,
  }) async {
    final attempts = Platform.isWindows ? _maxRetries : 1;
    for (var attempt = 1; ; attempt++) {
      before?.call();
      try {
        return await operation();
      } catch (error) {
        if (attempt == attempts) rethrow;
        final delay = Duration(milliseconds: _baseDelayMs << (attempt - 1));
        AppLogger.instance.event(
          LogEvents.storageSecureStorageRetryTrace,
          fields: {
            'attempt': LogValue.count(attempt),
            'total': LogValue.count(attempts),
            'delayMs': LogValue.elapsed(delay),
          },
          error: error,
        );
        await Future<void>.delayed(delay);
      }
    }
  }

  static const _openRouterKeyKey = 'api_key_openrouter';
  static const _openAiKeyKey = 'api_key_openai';
  static const _googleKeyKey = 'api_key_google';
  // v1 files and scheduled backups still derive encryption from this key.
  static const _backupEncryptionKeyKey = 'backup_encryption_key';
  static const _backupEncryptionVerifierKey = 'backup_encryption_verifier';
  static const _backupV2DeviceWrappingKeyKey = 'backup_v2_device_wrapping_key';
  static const _backupV2PassphraseKdfSaltKey = 'backup_v2_passphrase_kdf_salt';
  static const _backupV2PassphraseWrappingKeyKey =
      'backup_v2_passphrase_wrapping_key';
  static const _backupV2MigrationMarkerKey = 'backup_v2_keywrap_migrated_at';
  static const _backupV3KeyMaterialKey = 'backup_v3_key_material';
  static const _backupEncryptionConfigurationKeys = <String>[
    _backupEncryptionKeyKey,
    _backupEncryptionVerifierKey,
    _backupV2DeviceWrappingKeyKey,
    _backupV2PassphraseKdfSaltKey,
    _backupV2PassphraseWrappingKeyKey,
    _backupV2MigrationMarkerKey,
    _backupV3KeyMaterialKey,
  ];
  static const _pendingBackupRestoreTransactionKey =
      'pending_backup_restore_transaction_v1';
  static const _pendingAnonymousAccountSetupKey =
      'unboundchat.pending_anonymous_account_setup_v1';
  static const _workspaceOwnerInstallSecretKey =
      'unboundchat.workspace_owner_install_secret_v1';
  static const _legacyBackupVerifierVersion = 1;
  static const _backupVerifierVersion = 2;
  static const _legacyPbkdf2Iterations = 100000;
  static const _backupVerifierSaltLength = 32;
  static const _backupVerifierHashLength = 32;

  // App lock is device-wide, unlike account-owned API and backup secrets.
  // These keys deliberately bypass [_physicalKey] so account switches cannot
  // change the PIN protecting the same local app installation.
  static const _appLockPinVerifierKey = 'app_lock_pin_verifier_v1';
  static const _appLockPinThrottleKey = 'app_lock_pin_throttle_v1';
  static const _appLockPinVerifierCandidateKey =
      'app_lock_pin_verifier_candidate_v1';
  static const _appLockPinVerifierRollbackKey =
      'app_lock_pin_verifier_rollback_v1';
  static const _appLockPinVerifierTransactionKey =
      'app_lock_pin_verifier_transaction_v1';
  static const _appLockPinVerifierCommitKey = 'app_lock_pin_verifier_commit_v1';
  static const _appLockPinVerifierVersion = 1;
  static const _appLockPinThrottleVersion = 1;
  static const _appLockPinVerifierTransactionVersion = 1;
  static const _appLockPinSaltLength = 32;
  static const _appLockPinHashLength = 32;

  Future<String?> _readDeviceWide(String key) =>
      _withRetry(() => _storage.read(key: key));

  Future<void> _writeDeviceWide(String key, String value) =>
      _withRetry(() => _storage.write(key: key, value: value));

  Future<void> _deleteDeviceWide(String key) =>
      _withRetry(() => _storage.delete(key: key));

  /// Reconciles an interrupted app-lock PIN replacement.
  ///
  /// A prepared transaction restores the old PIN. A committed transaction
  /// finishes the new PIN. Callers must do this before trusting the active
  /// verifier so a crash can never leave an accidental winner.
  Future<void> reconcileAppLockPinVerifier() async {
    try {
      await _reconcileAppLockPinVerifier();
    } catch (error) {
      throw SecureStorageException(
        'Failed to reconcile app-lock PIN verifier',
        cause: error,
      );
    }
  }

  /// Replaces the salted Argon2id verifier through a recoverable journal.
  ///
  /// The old verifier remains the rollback copy until a separate commit marker
  /// is durably read back. Failures after the active write starts have unknown
  /// outcome and are reported with [AppLockPinSaveOutcomeUnknownException].
  Future<void> saveAppLockPinVerifier(
    String pin, {
    bool Function()? mutationIsCurrent,
  }) async {
    var activeWriteStarted = false;
    var revoked = false;
    void requireCurrent() {
      if (mutationIsCurrent != null && !mutationIsCurrent()) {
        revoked = true;
        throw StateError('App-lock PIN mutation owner changed');
      }
    }

    Future<void> writeOwned(String key, String value) async {
      await _withRetry(() {
        requireCurrent();
        return _storage.write(key: key, value: value);
      });
      if (await _readDeviceWide(key) != value) {
        throw StateError('App-lock secure record write was not durable');
      }
    }

    try {
      requireCurrent();
      await _reconcileAppLockPinVerifier();
      await _deleteAndConfirmAppLockRecord(_appLockPinVerifierCommitKey);
      await _deleteAndConfirmAppLockRecord(_appLockPinVerifierCandidateKey);
      await _deleteAndConfirmAppLockRecord(_appLockPinVerifierRollbackKey);

      final previous = await _readDeviceWide(_appLockPinVerifierKey);
      if (previous != null) _decodeAppLockPinVerifier(previous);

      final salt = _generateRandomBytes(_appLockPinSaltLength);
      final hash = await _deriveArgon2idPasswordKey(pin, salt);
      final candidate = jsonEncode({
        'version': _appLockPinVerifierVersion,
        'kdf': 'ARGON2ID',
        'kdf_version': currentArgon2idProfileVersion,
        'memory_kib': argon2idParameters.memoryKiB,
        'iterations': argon2idParameters.iterations,
        'parallelism': argon2idParameters.parallelism,
        'key_length': argon2idParameters.keyLengthBytes,
        'pin_length': pin.length,
        'salt': base64Encode(salt),
        'hash': base64Encode(hash),
      });
      await writeOwned(_appLockPinVerifierCandidateKey, candidate);
      if (previous != null) {
        await writeOwned(_appLockPinVerifierRollbackKey, previous);
      } else {
        // A missing rollback is meaningful for first setup. Clear any orphan
        // before writing the journal so recovery cannot revive an older PIN.
        await _deleteAndConfirmAppLockRecord(_appLockPinVerifierRollbackKey);
      }

      final prepared = _encodeAppLockPinVerifierTransaction(
        candidate: candidate,
        rollback: previous,
      );
      await writeOwned(_appLockPinVerifierTransactionKey, prepared);

      // From this point an error cannot prove whether the platform completed
      // the write. The prepared journal makes that uncertainty recoverable.
      requireCurrent();
      activeWriteStarted = true;
      await writeOwned(_appLockPinVerifierKey, candidate);

      final committed = _encodeAppLockPinVerifierCommit(candidate);
      await writeOwned(_appLockPinVerifierCommitKey, committed);
    } catch (error) {
      if (revoked) {
        // The admitted platform call has actually settled. Recovery remains
        // authorized even after the initiating UI/partition authority ends.
        try {
          await _reconcileAppLockPinVerifier();
          await _deleteAndConfirmAppLockRecord(_appLockPinVerifierCandidateKey);
          await _deleteAndConfirmAppLockRecord(_appLockPinVerifierRollbackKey);
        } catch (recoveryError) {
          throw AppLockPinSaveOutcomeUnknownException(cause: recoveryError);
        }
        throw AppLockPinMutationRevokedException(cause: error);
      }
      if (activeWriteStarted) {
        throw AppLockPinSaveOutcomeUnknownException(cause: error);
      }
      throw SecureStorageException(
        'Failed to save app-lock PIN verifier',
        cause: error,
      );
    }

    // Cleanup cannot change the already-confirmed commit. If it fails, the
    // commit marker is enough for the next read or restart to retry it.
    await _tryClearResolvedAppLockPinTransaction();
  }

  /// Returns null when no PIN exists and otherwise checks it in constant time.
  Future<bool?> verifyAppLockPin(String pin) async {
    try {
      await _reconcileAppLockPinVerifier();
      final encoded = await _readDeviceWide(_appLockPinVerifierKey);
      if (encoded == null) return null;
      final verifier = _decodeAppLockPinVerifier(encoded);
      final candidate = await _deriveArgon2idPasswordKey(
        pin,
        verifier.salt,
        parameters: verifier.argon2idParameters,
      );
      return _constantTimeEquals(candidate, verifier.hash);
    } catch (error) {
      throw SecureStorageException(
        'Failed to verify app-lock PIN',
        cause: error,
      );
    }
  }

  /// Opaque revision of the reconciled salted verifier. Never log this value.
  Future<String?> readAppLockPinVerifierRevision() async {
    await reconcileAppLockPinVerifier();
    final encoded = await _readDeviceWide(_appLockPinVerifierKey);
    if (encoded == null) return null;
    _decodeAppLockPinVerifier(encoded);
    return _appLockRecordDigest(encoded);
  }

  /// Whether a complete device-wide app-lock verifier exists.
  Future<bool> hasAppLockPinVerifier() async {
    try {
      await _reconcileAppLockPinVerifier();
      final encoded = await _readDeviceWide(_appLockPinVerifierKey);
      if (encoded == null) return false;
      _decodeAppLockPinVerifier(encoded);
      return true;
    } catch (error) {
      throw SecureStorageException(
        'Failed to inspect app-lock PIN verifier',
        cause: error,
      );
    }
  }

  /// Returns the PIN length stored with the secure verifier.
  Future<int?> getAppLockPinLength() async {
    try {
      await _reconcileAppLockPinVerifier();
      final encoded = await _readDeviceWide(_appLockPinVerifierKey);
      if (encoded == null) return null;
      return _decodeAppLockPinVerifier(encoded).pinLength;
    } catch (error) {
      throw SecureStorageException(
        'Failed to read app-lock PIN length',
        cause: error,
      );
    }
  }

  /// Removes every device-wide verifier transaction record.
  Future<void> deleteAppLockPinVerifier() async {
    try {
      await _deleteAndConfirmAppLockRecord(_appLockPinVerifierTransactionKey);
      await _deleteAndConfirmAppLockRecord(_appLockPinVerifierCommitKey);
      await _deleteAndConfirmAppLockRecord(_appLockPinVerifierCandidateKey);
      await _deleteAndConfirmAppLockRecord(_appLockPinVerifierRollbackKey);
      await _deleteDeviceWide(_appLockPinVerifierKey);
      if (await _readDeviceWide(_appLockPinVerifierKey) != null) {
        throw StateError('App-lock PIN verifier deletion was not durable');
      }
    } catch (error) {
      throw SecureStorageException(
        'Failed to delete app-lock PIN verifier',
        cause: error,
      );
    }
  }

  /// Reads the durable failed-attempt state for app-lock PIN checks.
  Future<({int failedAttempts, DateTime nextAllowedAt})?>
  readAppLockPinThrottle() async {
    try {
      final encoded = await _readDeviceWide(_appLockPinThrottleKey);
      if (encoded == null) return null;
      final map = jsonDecode(encoded) as Map<String, dynamic>;
      final failedAttempts = map['failed_attempts'] as int;
      final nextAllowedAtMs = map['next_allowed_at_ms'] as int;
      if (map['version'] != _appLockPinThrottleVersion ||
          failedAttempts < 1 ||
          failedAttempts > 30 ||
          nextAllowedAtMs < 0) {
        throw const FormatException('App-lock PIN throttle is invalid');
      }
      return (
        failedAttempts: failedAttempts,
        nextAllowedAt: DateTime.fromMillisecondsSinceEpoch(
          nextAllowedAtMs,
          isUtc: true,
        ),
      );
    } catch (error) {
      throw SecureStorageException(
        'Failed to read app-lock PIN throttle',
        cause: error,
      );
    }
  }

  /// Writes failed-attempt state before any PIN comparison begins.
  Future<void> writeAppLockPinThrottle({
    required int failedAttempts,
    required DateTime nextAllowedAt,
  }) async {
    if (failedAttempts < 1 || failedAttempts > 30) {
      throw ArgumentError.value(failedAttempts, 'failedAttempts');
    }
    try {
      final encoded = jsonEncode({
        'version': _appLockPinThrottleVersion,
        'failed_attempts': failedAttempts,
        'next_allowed_at_ms': nextAllowedAt.toUtc().millisecondsSinceEpoch,
      });
      await _writeDeviceWide(_appLockPinThrottleKey, encoded);
      final durable = await _readDeviceWide(_appLockPinThrottleKey);
      if (durable != encoded) {
        throw StateError('App-lock PIN throttle write was not durable');
      }
    } catch (error) {
      throw SecureStorageException(
        'Failed to save app-lock PIN throttle',
        cause: error,
      );
    }
  }

  /// Removes durable failed-attempt state after a valid PIN or replacement.
  Future<void> deleteAppLockPinThrottle() async {
    try {
      await _deleteDeviceWide(_appLockPinThrottleKey);
      if (await _readDeviceWide(_appLockPinThrottleKey) != null) {
        throw StateError('App-lock PIN throttle deletion was not durable');
      }
    } catch (error) {
      throw SecureStorageException(
        'Failed to delete app-lock PIN throttle',
        cause: error,
      );
    }
  }

  /// Persists the account-scoped backup restore journal in device-wrapped
  /// storage because it contains rollback copies of API credentials.
  Future<void> writePendingBackupRestoreTransaction(String value) =>
      _writeLogical(_pendingBackupRestoreTransactionKey, value);

  Future<String?> readPendingBackupRestoreTransaction() =>
      _readLogical(_pendingBackupRestoreTransactionKey);

  Future<void> deletePendingBackupRestoreTransaction() =>
      _deleteLogical(_pendingBackupRestoreTransactionKey);

  /// Opaque private-file bootstrap ownership survives encrypted DB replacement.
  /// The inactive operation coordinator validates its version and ID-only shape.
  Future<void> writePrivateFileBootstrap(String value) =>
      _writeLogical('private_file_bootstrap_v1', value);

  Future<String?> readPrivateFileBootstrap() =>
      _readLogical('private_file_bootstrap_v1');

  Future<void> deletePrivateFileBootstrap() =>
      _deleteLogical('private_file_bootstrap_v1');

  /// Per-install key for workspace ownership labels. Sign-out must retain it
  /// so existing labels remain verifiable. Never sync or export it, since
  /// sharing the key would let devices produce identical labels.
  Future<void> writeWorkspaceOwnerInstallSecret(String value) =>
      _writeLogical(_workspaceOwnerInstallSecretKey, value);

  Future<String?> readWorkspaceOwnerInstallSecret() =>
      _readLogical(_workspaceOwnerInstallSecretKey);

  /// Stores recovery-phrase-derived setup credentials across the Guest to
  /// authenticated partition switch. This key is deliberately device-scoped;
  /// the payload is bound to the synthetic account email before it is used.
  Future<void> writePendingAnonymousAccountSetup(String value) {
    return _withRetry(
      () => _storage.write(key: _pendingAnonymousAccountSetupKey, value: value),
      before: () => checkSyncStorageWrite(this),
    );
  }

  Future<String?> readPendingAnonymousAccountSetup() =>
      _withRetry(() => _storage.read(key: _pendingAnonymousAccountSetupKey));

  Future<void> deletePendingAnonymousAccountSetup() => _withRetry(
    () => _storage.delete(key: _pendingAnonymousAccountSetupKey),
    before: () => checkSyncStorageDelete(this),
  );

  /// Runs a complete local key snapshot check and replacement under one lock.
  /// No network operation may run inside this boundary.
  Future<bool> compareAndReplaceApiKeys(
    Map<String, String> expected,
    Map<String, String> replacement, {
    Future<void> Function()? onAgreed,
  }) => _withApiKeys(() async {
    if (!mapEquals(await _keysExportAllApiKeys(), expected)) return false;
    if (!mapEquals(expected, replacement)) {
      await _keysImportAllApiKeys(replacement);
    }
    await onAgreed?.call();
    return true;
  });

  /// Save a provider key without racing a whole-map import.
  Future<void> saveApiKey(ApiProvider provider, String key) =>
      _keysSaveApiKey(provider, key);

  /// Read one provider key.
  Future<String?> getApiKey(ApiProvider provider) =>
      _withApiKeys(() => _keysGetApiKey(provider));

  /// Delete one provider key under the shared mutation boundary.
  Future<void> deleteApiKey(ApiProvider provider) =>
      _withApiKeys(() => _keysDeleteApiKey(provider));

  /// Check whether a credential is stored, independently of its validity.
  Future<bool> hasApiKey(ApiProvider provider) =>
      _withApiKeys(() => _keysHasApiKey(provider));

  /// List configured providers from a consistent snapshot.
  Future<List<ApiProvider>> getConfiguredProviders() =>
      _withApiKeys(_keysGetConfiguredProviders);

  /// Delete the whole local key set.
  Future<void> deleteAllApiKeys() => _withApiKeys(_keysDeleteAllApiKeys);

  /// Export a consistent key snapshot for backup or sync.
  Future<Map<String, String>> exportAllApiKeys() =>
      _withApiKeys(_keysExportAllApiKeys);

  /// Reject names and values outside the supported key namespace.
  void validateApiKeyImport(Map<String, String> keys) =>
      _keysValidateApiKeyImport(keys);

  /// Import backup keys, preserving validation and rollback semantics.
  Future<void> importAllApiKeys(
    Map<String, String> keys, {
    bool clearExisting = true,
  }) => _withApiKeys(
    () => _keysImportAllApiKeys(keys, clearExisting: clearExisting),
  );

  /// Saves the backup passphrase using Argon2id-derived v3 key material.
  Future<void> saveBackupEncryptionKey(String key) async {
    try {
      final existing = await _readBackupV3KeyMaterial();
      final existingDeviceKey = existing == null
          ? null
          : Uint8List.fromList(base64Decode(existing.deviceWrappingKey));
      await _saveBackupV3KeyMaterialFromPassword(
        key,
        deviceWrappingKey: existingDeviceKey,
      );
      final durable = await _readBackupV3KeyMaterial();
      if (durable == null ||
          !await _verifyPasswordAgainstV3Material(key, durable)) {
        throw StateError('Argon2id backup key update was not durable');
      }

      try {
        await _deleteLegacyBackupKeyMaterial();
        await _writeLogical(
          _backupV2MigrationMarkerKey,
          DateTime.now().toIso8601String(),
        );
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.storageBackupKeyCleanupDegraded,
          error: error,
        );
      }
    } catch (e) {
      throw SecureStorageException(
        'Failed to save backup encryption key',
        cause: e,
      );
    }
  }

  /// Get the legacy v1 backup encryption key, if one is still present.
  ///
  /// New code should use [getBackupEncryptionKeyMaterial] for v2 backups.
  Future<String?> getBackupEncryptionKey() async {
    try {
      return await _readLogical(_backupEncryptionKeyKey);
    } catch (e) {
      throw SecureStorageException(
        'Failed to read backup encryption key',
        cause: e,
      );
    }
  }

  /// Deletes all backup passphrase, wrapping, and verifier material.
  Future<void> deleteBackupEncryptionKey() async {
    try {
      await _deleteLogical(_backupEncryptionKeyKey);
      await _deleteLogical(_backupEncryptionVerifierKey);
      await _deleteLogical(_backupV2DeviceWrappingKeyKey);
      await _deleteLogical(_backupV2PassphraseKdfSaltKey);
      await _deleteLogical(_backupV2PassphraseWrappingKeyKey);
      await _deleteLogical(_backupV3KeyMaterialKey);
      await _deleteLogical(_backupV2MigrationMarkerKey);
    } catch (e) {
      throw SecureStorageException(
        'Failed to delete backup encryption key',
        cause: e,
      );
    }
  }

  /// Checks whether any complete backup encryption material is configured.
  Future<bool> hasBackupEncryptionKey() async {
    try {
      if (await _readBackupV3KeyMaterial() != null ||
          await _readLegacyBackupV2KeyMaterial() != null) {
        return true;
      }
      final key = await _readLogical(_backupEncryptionKeyKey);
      return key != null && key.isNotEmpty;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.storageSecureStorageKeyCheckDegraded,
        fields: {'keyClass': LogValue.token('backup_encryption')},
        error: e,
      );
      throw BackupEncryptionConfigurationReadException(cause: e);
    }
  }

  /// Ensures legacy raw backup passwords have an Argon2id verifier.
  ///
  /// New v3 material is itself sufficient for constant-time password
  /// verification; this separate record exists for legacy migration only.
  Future<void> ensureBackupEncryptionVerifier() async {
    try {
      final existing = await _readLogical(_backupEncryptionVerifierKey);
      if (_tryDecodeBackupVerifier(existing) != null) {
        return;
      }

      final key = await _readLogical(_backupEncryptionKeyKey);
      if (key != null && key.isNotEmpty) {
        await _saveBackupEncryptionVerifier(key);
      }
    } catch (e) {
      throw SecureStorageException(
        'Failed to migrate backup encryption verifier',
        cause: e,
      );
    }
  }

  /// Ensures Argon2id v3 wrapping material exists.
  ///
  /// A complete legacy v2 wrapping key is hardened with Argon2id without
  /// needing the deleted raw password. Restoring by password repeats the
  /// documented PBKDF2 compatibility prehash before Argon2id. The v3 material
  /// is committed in one secure-storage write before legacy fields are removed.
  Future<void> ensureBackupV2KeyMaterial() async {
    try {
      if (await _readBackupV3KeyMaterial() != null) {
        await _deleteLegacyBackupKeyMaterial();
        return;
      }
      if (await _readLogical(_backupV3KeyMaterialKey) != null) {
        throw StateError('Stored Argon2id backup key material is invalid');
      }

      final legacyMaterial = await _readLegacyBackupV2KeyMaterial();
      if (legacyMaterial != null) {
        await _migrateLegacyBackupV2KeyMaterial(legacyMaterial);
        return;
      }

      final legacyPassword = await _readLogical(_backupEncryptionKeyKey);
      if (legacyPassword == null || legacyPassword.isEmpty) {
        return;
      }

      await _saveBackupV3KeyMaterialFromPassword(legacyPassword);
      await _saveBackupEncryptionVerifier(legacyPassword);
      await _deleteLegacyBackupKeyMaterial();
      await _writeLogical(
        _backupV2MigrationMarkerKey,
        DateTime.now().toIso8601String(),
      );
    } catch (e) {
      throw SecureStorageException(
        'Failed to migrate backup key material to Argon2id',
        cause: e,
      );
    }
  }

  /// Gets local key material for unattended wrapped encrypted backups.
  Future<BackupEncryptionKeyMaterial?> getBackupEncryptionKeyMaterial() async {
    await ensureBackupV2KeyMaterial();
    return _readBackupV3KeyMaterial();
  }

  /// Exports the complete validated v3 record for an explicit local carry-over.
  ///
  /// The returned value is opaque outside this library: callers can move it
  /// between identity-scoped stores, but cannot accidentally reconstruct a
  /// partial record from only the verifier. Detection does not mutate or
  /// upgrade legacy records.
  Future<BackupEncryptionConfiguration?>
  exportBackupEncryptionConfiguration() async {
    try {
      final encodedMaterial = await _readLogical(_backupV3KeyMaterialKey);
      if (encodedMaterial == null ||
          encodedMaterial.isEmpty ||
          await _readBackupV3KeyMaterial() == null) {
        return null;
      }

      final encodedVerifier = await _readLogical(_backupEncryptionVerifierKey);
      if (encodedVerifier != null &&
          _tryDecodeBackupVerifier(encodedVerifier) == null) {
        return null;
      }
      return BackupEncryptionConfiguration._(
        encodedKeyMaterial: encodedMaterial,
        encodedVerifier: encodedVerifier,
      );
    } catch (e) {
      throw SecureStorageException(
        'Failed to export backup encryption configuration',
        cause: e,
      );
    }
  }

  /// Whether this identity has any backup-encryption storage, including an
  /// incomplete record that must be treated as a target conflict.
  Future<bool> hasAnyBackupEncryptionConfiguration() async {
    try {
      for (final key in _backupEncryptionConfigurationKeys) {
        final value = await _readLogical(key);
        if (value != null && value.isNotEmpty) return true;
      }
      return false;
    } catch (e) {
      throw SecureStorageException(
        'Failed to inspect backup encryption configuration',
        cause: e,
      );
    }
  }

  /// Installs an opaque, already-validated v3 configuration into this identity.
  ///
  /// This write is deliberately not presented as transactional. The Guest
  /// carry-over owns the surrounding recovery journal and rollback callback.
  Future<void> importBackupEncryptionConfiguration(
    BackupEncryptionConfiguration configuration,
  ) async {
    try {
      await _writeLogical(
        _backupV3KeyMaterialKey,
        configuration._encodedKeyMaterial,
      );
      final verifier = configuration._encodedVerifier;
      if (verifier == null) {
        await _deleteLogical(_backupEncryptionVerifierKey);
      } else {
        await _writeLogical(_backupEncryptionVerifierKey, verifier);
      }

      final installed = await exportBackupEncryptionConfiguration();
      if (installed != configuration) {
        throw StateError('Backup encryption carry-over was not durable');
      }
    } catch (e) {
      throw SecureStorageException(
        'Failed to import backup encryption configuration',
        cause: e,
      );
    }
  }

  /// Verifies backup encryption password input without raw comparison.
  Future<bool> verifyBackupEncryptionPassword(String password) async {
    try {
      final v3Material = await _readBackupV3KeyMaterial();
      if (v3Material != null) {
        return _verifyPasswordAgainstV3Material(password, v3Material);
      }
      if (await _readLogical(_backupV3KeyMaterialKey) != null) {
        throw StateError('Stored Argon2id backup key material is invalid');
      }

      var verifier = _tryDecodeBackupVerifier(
        await _readLogical(_backupEncryptionVerifierKey),
      );
      if (verifier == null) {
        final key = await _readLogical(_backupEncryptionKeyKey);
        if (key == null || key.isEmpty) {
          return false;
        }
        await _saveBackupEncryptionVerifier(key);
        verifier = _tryDecodeBackupVerifier(
          await _readLogical(_backupEncryptionVerifierKey),
        );
      }
      if (verifier == null) {
        return false;
      }

      final candidate = switch (verifier.kdf) {
        _BackupVerifierKdf.argon2id => await _deriveArgon2idPasswordKey(
          password,
          verifier.salt,
          parameters: verifier.argon2idParameters!,
        ),
        _BackupVerifierKdf.legacyPbkdf2Sha256 =>
          await _deriveLegacyPbkdf2PasswordKey(password, verifier.salt),
      };
      final matches = _constantTimeEquals(candidate, verifier.hash);
      if (matches && verifier.kdf == _BackupVerifierKdf.legacyPbkdf2Sha256) {
        await _saveBackupEncryptionVerifier(password);
      }
      return matches;
    } catch (e) {
      throw SecureStorageException(
        'Failed to verify backup encryption password',
        cause: e,
      );
    }
  }

  Future<void> _saveBackupEncryptionVerifier(String password) async {
    final salt = _generateRandomBytes(_backupVerifierSaltLength);
    final hash = await _deriveArgon2idPasswordKey(password, salt);
    final verifier = jsonEncode({
      'version': _backupVerifierVersion,
      'kdf': 'ARGON2ID',
      'kdf_version': currentArgon2idProfileVersion,
      'memory_kib': argon2idParameters.memoryKiB,
      'iterations': argon2idParameters.iterations,
      'parallelism': argon2idParameters.parallelism,
      'key_length': argon2idParameters.keyLengthBytes,
      'salt': base64Encode(salt),
      'hash': base64Encode(hash),
    });
    await _writeLogical(_backupEncryptionVerifierKey, verifier);
  }

  Future<void> _saveBackupV3KeyMaterialFromPassword(
    String password, {
    Uint8List? deviceWrappingKey,
  }) async {
    final salt = _generateRandomBytes(_backupVerifierSaltLength);
    final passphraseWrappingKey = await _deriveArgon2idPasswordKey(
      password,
      salt,
    );
    await _writeBackupV3KeyMaterial(
      salt: salt,
      passphraseWrappingKey: passphraseWrappingKey,
      deviceWrappingKey:
          deviceWrappingKey ?? _generateRandomBytes(_backupVerifierHashLength),
      passphraseKdf: BackupPassphraseKdf.argon2id,
    );
  }

  Future<void> _migrateLegacyBackupV2KeyMaterial(
    ({Uint8List salt, Uint8List passphraseKey, Uint8List deviceKey}) legacy,
  ) async {
    final hardenedKey = await crypto_isolate.deriveArgon2idKeyInBackground(
      secret: legacy.passphraseKey,
      salt: legacy.salt,
      parameters: argon2idParameters,
    );
    await _writeBackupV3KeyMaterial(
      salt: legacy.salt,
      passphraseWrappingKey: hardenedKey,
      deviceWrappingKey: legacy.deviceKey,
      passphraseKdf: BackupPassphraseKdf.argon2idAfterPbkdf2Sha256,
    );
    if (await _readBackupV3KeyMaterial() == null) {
      throw StateError('Argon2id backup key migration was not durable');
    }
    await _deleteLegacyBackupKeyMaterial();
    await _writeLogical(
      _backupV2MigrationMarkerKey,
      DateTime.now().toIso8601String(),
    );
  }

  Future<void> _writeBackupV3KeyMaterial({
    required Uint8List salt,
    required Uint8List passphraseWrappingKey,
    required Uint8List deviceWrappingKey,
    required BackupPassphraseKdf passphraseKdf,
  }) {
    return _writeLogical(
      _backupV3KeyMaterialKey,
      jsonEncode({
        'version': 1,
        'kdf_version': currentArgon2idProfileVersion,
        'kdf': passphraseKdf.name,
        'memory_kib': argon2idParameters.memoryKiB,
        'iterations': argon2idParameters.iterations,
        'parallelism': argon2idParameters.parallelism,
        'key_length': argon2idParameters.keyLengthBytes,
        if (passphraseKdf == BackupPassphraseKdf.argon2idAfterPbkdf2Sha256) ...{
          'prehash': 'PBKDF2-SHA256',
          'prehash_iterations': _legacyPbkdf2Iterations,
        },
        'salt': base64Encode(salt),
        'passphrase_wrapping_key': base64Encode(passphraseWrappingKey),
        'device_wrapping_key': base64Encode(deviceWrappingKey),
      }),
    );
  }

  Future<void> _deleteLegacyBackupKeyMaterial() async {
    await _deleteLogical(_backupEncryptionKeyKey);
    await _deleteLogical(_backupEncryptionVerifierKey);
    await _deleteLogical(_backupV2PassphraseKdfSaltKey);
    await _deleteLogical(_backupV2PassphraseWrappingKeyKey);
    await _deleteLogical(_backupV2DeviceWrappingKeyKey);
  }

  Future<BackupEncryptionKeyMaterial?> _readBackupV3KeyMaterial() async {
    final encoded = await _readLogical(_backupV3KeyMaterialKey);
    if (encoded == null) {
      return null;
    }
    try {
      final map = jsonDecode(encoded) as Map<String, dynamic>;
      final kdf = BackupPassphraseKdf.values.firstWhere(
        (value) => value.name == map['kdf'],
      );
      final salt = base64Decode(map['salt'] as String);
      final passphraseKey = base64Decode(
        map['passphrase_wrapping_key'] as String,
      );
      final deviceKey = base64Decode(map['device_wrapping_key'] as String);
      final validPrehash =
          kdf != BackupPassphraseKdf.argon2idAfterPbkdf2Sha256 ||
          (map['prehash'] == 'PBKDF2-SHA256' &&
              map['prehash_iterations'] == _legacyPbkdf2Iterations);
      final profile =
          _supportedArgon2idProfiles[(map['kdf_version'] as int?) ?? 1];
      if (map['version'] != 1 ||
          profile == null ||
          map['memory_kib'] != profile.memoryKiB ||
          map['iterations'] != profile.iterations ||
          map['parallelism'] != profile.parallelism ||
          map['key_length'] != profile.keyLengthBytes ||
          !validPrehash ||
          salt.length != _backupVerifierSaltLength ||
          passphraseKey.length != _backupVerifierHashLength ||
          deviceKey.length != _backupVerifierHashLength) {
        throw const FormatException('Backup V3 key material is invalid');
      }
      return BackupEncryptionKeyMaterial(
        passphraseKdfSalt: base64Encode(salt),
        passphraseWrappingKey: base64Encode(passphraseKey),
        deviceWrappingKey: base64Encode(deviceKey),
        passphraseKdf: kdf,
        argon2idProfileVersion: (map['kdf_version'] as int?) ?? 1,
        argon2idParameters: profile,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.storageBackupKeyMaterialDecodeDegraded,
        fields: {
          'version': LogValue.token('v3'),
          'errorCode': LogValue.errorCode(
            AppErrorCode.backupEncryptionConfigurationReadFailed,
          ),
        },
        error: error,
        stackTrace: stackTrace,
      );
      throw BackupEncryptionConfigurationReadException(cause: error);
    }
  }

  Future<({Uint8List salt, Uint8List passphraseKey, Uint8List deviceKey})?>
  _readLegacyBackupV2KeyMaterial() async {
    final salt = await _readLogical(_backupV2PassphraseKdfSaltKey);
    final passphraseKey = await _readLogical(_backupV2PassphraseWrappingKeyKey);
    final deviceKey = await _readLogical(_backupV2DeviceWrappingKeyKey);
    if (salt == null && passphraseKey == null && deviceKey == null) {
      return null;
    }
    try {
      if (salt == null || passphraseKey == null || deviceKey == null) {
        throw const FormatException('Backup V2 key material is incomplete');
      }
      final decodedSalt = Uint8List.fromList(base64Decode(salt));
      final decodedPassphraseKey = Uint8List.fromList(
        base64Decode(passphraseKey),
      );
      final decodedDeviceKey = Uint8List.fromList(base64Decode(deviceKey));
      if (decodedSalt.length != _backupVerifierSaltLength ||
          decodedPassphraseKey.length != _backupVerifierHashLength ||
          decodedDeviceKey.length != _backupVerifierHashLength) {
        throw const FormatException('Backup V2 key material is invalid');
      }
      return (
        salt: decodedSalt,
        passphraseKey: decodedPassphraseKey,
        deviceKey: decodedDeviceKey,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.storageBackupKeyMaterialDecodeDegraded,
        fields: {
          'version': LogValue.token('v2'),
          'errorCode': LogValue.errorCode(
            AppErrorCode.backupEncryptionConfigurationReadFailed,
          ),
        },
        error: error,
        stackTrace: stackTrace,
      );
      throw BackupEncryptionConfigurationReadException(cause: error);
    }
  }

  Future<bool> _verifyPasswordAgainstV3Material(
    String password,
    BackupEncryptionKeyMaterial material,
  ) async {
    final salt = Uint8List.fromList(base64Decode(material.passphraseKdfSalt));
    final Uint8List argonSecret;
    switch (material.passphraseKdf) {
      case BackupPassphraseKdf.argon2id:
        argonSecret = Uint8List.fromList(utf8.encode(password));
      case BackupPassphraseKdf.argon2idAfterPbkdf2Sha256:
        argonSecret = await _deriveLegacyPbkdf2PasswordKey(password, salt);
    }
    final candidate = await crypto_isolate.deriveArgon2idKeyInBackground(
      secret: argonSecret,
      salt: salt,
      parameters: material.argon2idParameters,
    );
    final expected = Uint8List.fromList(
      base64Decode(material.passphraseWrappingKey),
    );
    return _constantTimeEquals(candidate, expected);
  }

  Future<Uint8List> _deriveArgon2idPasswordKey(
    String password,
    Uint8List salt, {
    crypto_isolate.Argon2idParameters? parameters,
  }) => crypto_isolate.deriveArgon2idKeyInBackground(
    secret: Uint8List.fromList(utf8.encode(password)),
    salt: salt,
    parameters: parameters ?? argon2idParameters,
  );

  Future<Uint8List> _deriveLegacyPbkdf2PasswordKey(
    String password,
    Uint8List salt,
  ) => crypto_isolate.deriveKeyInBackground(
    passphrase: password,
    salt: salt,
    iterations: _legacyPbkdf2Iterations,
    keyLengthBytes: _backupVerifierHashLength,
  );

  Uint8List _generateRandomBytes(int length) {
    final random = SecureRandom.defaultRandom;
    final bytes = Uint8List(length);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = random.nextInt(256);
    }
    return bytes;
  }

  _BackupEncryptionVerifier? _tryDecodeBackupVerifier(String? json) {
    if (json == null || json.isEmpty) {
      return null;
    }
    try {
      final map = jsonDecode(json) as Map<String, dynamic>;
      final salt = base64Decode(map['salt'] as String);
      final hash = base64Decode(map['hash'] as String);
      if (salt.length != _backupVerifierSaltLength ||
          hash.length != _backupVerifierHashLength) {
        throw const FormatException('Backup verifier material is invalid');
      }

      final _BackupVerifierKdf kdf;
      crypto_isolate.Argon2idParameters? profile;
      if (map['version'] == _backupVerifierVersion &&
          map['kdf'] == 'ARGON2ID') {
        profile = _supportedArgon2idProfiles[(map['kdf_version'] as int?) ?? 1];
        if (profile == null ||
            map['memory_kib'] != profile.memoryKiB ||
            map['iterations'] != profile.iterations ||
            map['parallelism'] != profile.parallelism ||
            map['key_length'] != profile.keyLengthBytes) {
          throw const FormatException('Backup verifier profile is invalid');
        }
        kdf = _BackupVerifierKdf.argon2id;
      } else if (map['version'] == _legacyBackupVerifierVersion &&
          map['kdf'] == 'PBKDF2-SHA256' &&
          map['iterations'] == _legacyPbkdf2Iterations) {
        kdf = _BackupVerifierKdf.legacyPbkdf2Sha256;
      } else {
        throw const FormatException('Backup verifier version is invalid');
      }
      return _BackupEncryptionVerifier(
        kdf: kdf,
        salt: Uint8List.fromList(salt),
        hash: Uint8List.fromList(hash),
        argon2idParameters: profile,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.storageBackupVerifierDecodeDegraded,
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  bool _constantTimeEquals(Uint8List a, Uint8List b) {
    var diff = a.length ^ b.length;
    final maxLength = a.length > b.length ? a.length : b.length;
    for (var i = 0; i < maxLength; i++) {
      final ai = i < a.length ? a[i] : 0;
      final bi = i < b.length ? b[i] : 0;
      diff |= ai ^ bi;
    }
    return diff == 0;
  }

  /// Deletes and verifies the complete physical namespace for this account.
  ///
  /// Enumeration deliberately includes keys unknown to this app version so
  /// orphaned connector, sync, provider, and backup credentials cannot survive
  /// account deletion. Guest keys are unprefixed and are never selected.
  Future<void> deleteAccountNamespace() async {
    if (!localDataIdentity.isAuthenticated) {
      throw SecureStorageException(
        'Account namespace deletion requires authentication',
      );
    }
    final prefix = 'unboundchat.${localDataIdentity.namespace}.';
    SecureStorageReadCache.clearAll();
    try {
      final existing = await _withRetry(_storage.readAll);
      final accountKeys = existing.keys
          .where((key) => key.startsWith(prefix))
          .toList(growable: false);
      for (final key in accountKeys) {
        await _withRetry(() => _storage.delete(key: key));
      }
      final remaining = await _withRetry(_storage.readAll);
      if (remaining.keys.any((key) => key.startsWith(prefix))) {
        throw StateError('Account secure-storage namespace remains');
      }
    } catch (error) {
      throw SecureStorageException(
        'Failed to delete account secure-storage namespace',
        cause: error,
      );
    } finally {
      SecureStorageReadCache.clearAll();
    }
  }

  /// Read a value by key.
  Future<String?> read(String key) =>
      _runLogical(() => _readLogical(key), 'Failed to read secure value');

  /// Write a value by key.
  Future<void> write(String key, String value) => _runLogical(
    () => _writeLogical(key, value),
    'Failed to write secure value',
  );

  /// Delete a value by key.
  Future<void> delete(String key) =>
      _runLogical(() => _deleteLogical(key), 'Failed to delete secure value');

  Future<T> _runLogical<T>(Future<T> Function() action, String message) async {
    try {
      return await action();
    } on SyncStorageDeleteRefused {
      rethrow;
    } catch (error, stackTrace) {
      Error.throwWithStackTrace(
        SecureStorageException(message, cause: error),
        stackTrace,
      );
    }
  }

  /// Check if a key exists
  Future<bool> containsKey(String key) async {
    try {
      return await _readLogical(key) != null;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.storageSecureStorageKeyCheckDegraded,
        fields: {'keyClass': LogValue.token('generic')},
        error: e,
      );
      return false;
    }
  }
}

/// Passphrase derivation used by a wrapped backup's passphrase key.
enum BackupPassphraseKdf {
  /// Direct Argon2id derivation for newly configured passphrases.
  argon2id,

  /// Argon2id applied to the historical PBKDF2-derived wrapping key.
  ///
  /// This preserves restore compatibility after automatically hardening a
  /// device that no longer stores the original passphrase.
  argon2idAfterPbkdf2Sha256,
}

/// Opaque, validated secure-storage record for backup encryption.
///
/// Equality compares the complete record so a carry-over can verify that both
/// key material and the optional verifier were installed unchanged.
@immutable
final class BackupEncryptionConfiguration {
  const BackupEncryptionConfiguration._({
    required String encodedKeyMaterial,
    required String? encodedVerifier,
  }) : _encodedKeyMaterial = encodedKeyMaterial,
       _encodedVerifier = encodedVerifier;

  final String _encodedKeyMaterial;
  final String? _encodedVerifier;

  /// Returns a salted digest suitable for proving ownership of this key.
  ///
  /// The Guest carry-over journal persists this digest and its random salt,
  /// never the opaque key material itself. The optional verifier is excluded
  /// so a partially installed configuration can still be safely identified
  /// and removed after an interrupted import.
  String computeKeyMaterialOwnershipDigest(List<int> salt) {
    return crypto.sha256.convert([
      ...salt,
      ...utf8.encode(_encodedKeyMaterial),
    ]).toString();
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BackupEncryptionConfiguration &&
          other._encodedKeyMaterial == _encodedKeyMaterial &&
          other._encodedVerifier == _encodedVerifier;

  @override
  int get hashCode => Object.hash(_encodedKeyMaterial, _encodedVerifier);
}

/// Local key material used to create wrapped encrypted backups.
///
/// Secret values are base64-encoded 32-byte values. [passphraseKdf] and
/// [argon2idParameters] are persisted with the material and copied into each
/// backup envelope so another device can derive the same wrapping key.
class BackupEncryptionKeyMaterial {
  const BackupEncryptionKeyMaterial({
    required this.passphraseKdfSalt,
    required this.passphraseWrappingKey,
    required this.deviceWrappingKey,
    required this.passphraseKdf,
    required this.argon2idParameters,
    required this.argon2idProfileVersion,
  });

  final String passphraseKdfSalt;
  final String passphraseWrappingKey;
  final String deviceWrappingKey;
  final BackupPassphraseKdf passphraseKdf;
  final crypto_isolate.Argon2idParameters argon2idParameters;
  final int argon2idProfileVersion;
}

/// Supported API providers
enum ApiProvider {
  openRouter,
  openAi,
  google;

  String get displayName {
    switch (this) {
      case ApiProvider.openRouter:
        return 'OpenRouter';
      case ApiProvider.openAi:
        return 'OpenAI';
      case ApiProvider.google:
        return 'Google';
    }
  }
}

/// Exception thrown when secure storage operations fail
class SecureStorageException with LoggableError implements Exception {
  SecureStorageException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String get errorCode => AppErrorCode.secureStorageFailureUnclassified;

  @override
  String toString() => 'SecureStorageException: $message';
}

/// Revocation was observed after every dispatched write settled and the
/// prepared verifier rollback completed. This proves a refused replacement;
/// failed or uncertain reconciliation retains its distinct unknown outcome.
final class AppLockPinMutationRevokedException extends SecureStorageException {
  AppLockPinMutationRevokedException({Object? cause})
    : super('App-lock PIN replacement authority was revoked', cause: cause);
}

/// The presence of an API key could not be read from secure storage.
///
/// Distinct from a successful read that finds no configured key.
final class ApiKeyConfigurationReadException extends SecureStorageException {
  ApiKeyConfigurationReadException({Object? cause})
    : super('Failed to determine API key configuration', cause: cause);
}

/// The backup encryption setting could not be determined from secure storage.
///
/// Distinct from a successful read that finds no configured passphrase.
final class BackupEncryptionConfigurationReadException
    extends SecureStorageException {
  BackupEncryptionConfigurationReadException({Object? cause})
    : super(
        'Failed to determine backup encryption configuration',
        cause: cause,
      );

  @override
  String get errorCode => AppErrorCode.backupEncryptionConfigurationReadFailed;
}

bool _sameArgon2idParameters(
  crypto_isolate.Argon2idParameters left,
  crypto_isolate.Argon2idParameters right,
) =>
    left.memoryKiB == right.memoryKiB &&
    left.iterations == right.iterations &&
    left.parallelism == right.parallelism &&
    left.keyLengthBytes == right.keyLengthBytes;

enum _BackupVerifierKdf { legacyPbkdf2Sha256, argon2id }

class _BackupEncryptionVerifier {
  const _BackupEncryptionVerifier({
    required this.kdf,
    required this.salt,
    required this.hash,
    this.argon2idParameters,
  });

  final _BackupVerifierKdf kdf;
  final Uint8List salt;
  final Uint8List hash;
  final crypto_isolate.Argon2idParameters? argon2idParameters;
}
