// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/departed_account_erasure.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_event.dart' show LogOutcome;
import '../../logging/log_fields.dart';
import '../../logging/failure_diagnostics.dart';
import '../../storage/secure_storage_service.dart';
import '../bounded_postgrest.dart';
import '../sync_auth_failure.dart' show SyncAuthContextChanged;
import '../sync_auth_service.dart'
    show SyncAccountOperationAuthority, SyncEncryptionIdentityDenied;
import 'cloud_account_state_service.dart' show CloudAccountStateService;
import 'remote_data_wiper.dart' show RemoteWipeAuthority;
import '../sync_encryption_service.dart';
import '../sync_identity_guard.dart';
import '../sync_types.dart';

/// Captures the local evidence needed before probing server eligibility.
typedef CaptureMalformedIdentity =
    Future<Future<bool> Function()?> Function(
      SecureStorageService storage,
      SyncEncryptionService encryption, {
      required bool Function() isCurrent,
      required void Function() onMutation,
    });

typedef _PendingIdentity = ({String salt, String ciphertext, String nonce});

/// Reset evidence retained during an encryption identity operation.
typedef PendingIdentityWipe = ({
  int generation,
  String nonce,
  bool blobCleanupPending,
});
typedef _Journal = ({String raw, _PendingIdentity pending});

enum _IdentityConfirmation { confirmed, conflict, pending }

typedef _IdentitySnapshot = ({
  String? journal,
  int? generation,
  PendingIdentityWipe? pendingWipe,
});

/// Captured session and physical store for one setup or exact retry.
class SyncEncryptionIdentityOperation {
  SyncEncryptionIdentityOperation._(this._store, this._authority, this.owner)
    : _namespace = mutationNamespaceOf(_store._secureStorage),
      _partitionEpoch = _store._ownershipGuard.partitionEpoch,
      _revision = const Uuid().v4();

  final EncryptionIdentityStore _store;
  final RemoteWipeAuthority _authority;
  final String owner;
  final Object _namespace;
  final Object? _partitionEpoch;
  final String _revision;
  late final _IdentitySnapshot _snapshot;

  void requireCurrent() {
    _authority.requireCurrent();
    if (!_store._ownershipGuard.matchesPartitionEpoch(_partitionEpoch) ||
        mutationNamespaceOf(_store._secureStorage) != _namespace ||
        (_namespace is String &&
            _store._secureStorage.localDataIdentity.userId != owner) ||
        !_store._ownershipGuard.permitsSync) {
      throw const SyncAuthContextChanged();
    }
  }

  /// Call within the namespace FIFO before writing or deleting derived keys.
  Future<void> checkKeyWrite(SecureStorageService storage) async {
    // The native veto is scoped to the exact handle used for retries.
    if (!identical(storage, _store._secureStorage)) {
      throw const SyncAuthContextChanged();
    }
    await _store._requireSnapshot(this, _snapshot);
  }

  /// Fences native retries as well as the FIFO comparison at key admission.
  Future<T> guardKeyMaterial<T>(Future<T> Function() action) async {
    requireCurrent();
    try {
      final storage = _store._secureStorage;
      late T result;
      await withSyncStorageDeleteVeto(storage, requireCurrent, () async {
        result = await withSyncStorageWriteVeto(
          storage,
          requireCurrent,
          action,
        );
      });
      requireCurrent();
      return result;
    } catch (error, stackTrace) {
      // The encryption owner reports local storage failures; keep stale
      // authority distinct so a caller cannot run successor cleanup.
      requireCurrent();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  bool get hasPendingJournal => _snapshot.journal != null;

  Future<bool> Function(EncryptedSyncData)? _verifyPeer;

  /// A retry from the same words can encounter another device's random nonce.
  void allowWordPeer(SyncEncryptionService key, SyncCiphertextContext context) {
    requireCurrent();
    final salt = key.salt;
    if (_snapshot.pendingWipe != null || salt == null) return;
    _verifyPeer = (data) async =>
        identical(key.salt, salt) &&
        await key.tryDecryptVerifier(data, context: context) &&
        identical(key.salt, salt);
  }

  Future<void> close() => _authority.close();
}

/// Salt, staged encryption identity and server passphrase verifier persistence.
final class EncryptionIdentityStore {
  EncryptionIdentityStore({
    required SupabaseClient supabase,
    required SecureStorageService secureStorage,
    required SyncIdentityGuard ownershipGuard,
    required bool Function() isOffline,
    required this.bootstrapRefusal,
    required void Function(String?) setLastError,
    required Future<T> Function<T>(
      Future<T> Function() operation, {
      required String operationName,
      Duration? within,
    })
    boundedAuthRead,
    required Future<T> Function<T>(
      Future<T> Function() operation, {
      required String operationName,
      Duration? within,
    })
    boundedAuthWrite,
    required Future<bool> Function(
      String userId,
      PendingIdentityWipe pending, {
      SyncAccountOperationAuthority? authority,
      Future<void> Function()? checkSnapshot,
    })
    completePendingBlobCleanup,
    required SyncEncryptionIdentityDenied Function(PostgrestException)
    identityDenied,
    required String encryptionSaltKey,
    required String pendingEncryptionIdentityKey,
    required String resetGenerationKey,
    required String pendingRemoteWipeKey,
  }) : _supabase = supabase,
       _secureStorage = secureStorage,
       _ownershipGuard = ownershipGuard,
       _isOffline = isOffline,
       _setLastError = setLastError,
       _boundedAuthRead = boundedAuthRead,
       _boundedAuthWrite = boundedAuthWrite,
       _completePendingBlobCleanup = completePendingBlobCleanup,
       _identityDenied = identityDenied,
       _keyEncryptionSalt = encryptionSaltKey,
       _keyPendingEncryptionIdentity = pendingEncryptionIdentityKey,
       _keyResetGeneration = resetGenerationKey,
       _keyPendingRemoteWipe = pendingRemoteWipeKey;

  final SupabaseClient _supabase;
  final SecureStorageService _secureStorage;
  final SyncIdentityGuard _ownershipGuard;
  final bool Function() _isOffline;

  /// Null when the ciphertext session is admitted, otherwise why not.
  final Future<FailureDiagnostic?> Function() bootstrapRefusal;
  final void Function(String?) _setLastError;
  final Future<T> Function<T>(
    Future<T> Function() operation, {
    required String operationName,
    Duration? within,
  })
  _boundedAuthRead;
  final Future<T> Function<T>(
    Future<T> Function() operation, {
    required String operationName,
    Duration? within,
  })
  _boundedAuthWrite;
  final Future<bool> Function(
    String userId,
    PendingIdentityWipe pending, {
    SyncAccountOperationAuthority? authority,
    Future<void> Function()? checkSnapshot,
  })
  _completePendingBlobCleanup;
  final SyncEncryptionIdentityDenied Function(PostgrestException)
  _identityDenied;
  final String _keyEncryptionSalt;
  final String _keyPendingEncryptionIdentity;
  final String _keyResetGeneration;
  final String _keyPendingRemoteWipe;

  User? get currentUser => _supabase.auth.currentUser;
  set _lastError(String? value) => _setLastError(value);
  Future<Uint8List?>? _saltInFlight;
  Session? _saltSession;

  /// Reads the authoritative salt without adopting a replacement identity.
  ///
  /// Only explicit setup/reconciliation may update the local salt/generation.
  /// Null means no configured salt; unavailable reads throw so callers cannot
  /// mistake an offline or locked profile for a new account.
  Future<Uint8List?> getStoredSalt() async {
    if (_isOffline()) {
      throw const SyncReasonException(SyncStatusReason.networkErrorWillRetry);
    }
    final session = _supabase.auth.currentSession;
    final active = _saltInFlight;
    if (active != null && identical(session, _saltSession)) return active;
    _saltSession = session;
    final probe = _readStoredSalt();
    _saltInFlight = probe;
    try {
      return await probe;
    } finally {
      if (identical(_saltInFlight, probe)) _saltInFlight = null;
    }
  }

  Future<Uint8List?> _readStoredSalt() async {
    try {
      final userId = currentUser?.id;
      if (userId == null) {
        throw const SyncOwnershipException(
          SyncOwnershipFailure.noAuthenticatedSession,
        );
      }
      _ownershipGuard.requireOwnedAuthenticatedPartition();
      final refusal = await bootstrapRefusal();
      if (refusal != null) throw refusal;
      final response = await _boundedAuthRead(
        () => _supabase
            .from('user_sync_profiles')
            .select('encryption_salt, is_deleted, reset_generation')
            .eq('id', userId)
            .maybeSingle(),
        operationName: 'salt_read',
      );
      if (_ownershipGuard.requireOwnedAuthenticatedPartition() != userId) {
        throw const SyncOwnershipException(
          SyncOwnershipFailure.identityMismatch,
        );
      }
      final saltString = response?['encryption_salt'] as String?;
      if (response == null ||
          response['is_deleted'] == true ||
          saltString == null ||
          saltString == 'DELETED') {
        _lastError = 'Account was wiped - please set up encryption again';
        return null;
      }

      final salt = base64Decode(saltString);
      _lastError = null;
      return salt;
    } on BoundedRemoteTimeout {
      // The bounded operation logged UNKNOWN; do not relabel it as failure.
      rethrow;
    } catch (error, stackTrace) {
      // A not-ready partition or a bootstrap retry-window skip is a local wait
      // that did no remote work; the caller reports it once instead of a
      // second failure row here.
      if (!(error is SyncOwnershipException &&
              error.failure == SyncOwnershipFailure.partitionNotReady ||
          error is FailureDiagnostic && error.outcome == LogOutcome.blocked)) {
        final diagnostic = FailureDiagnostic.cloudAccount(error);
        AppLogger.instance.event(
          LogEvents.syncEncryptionIdentityFailed,
          fields: {
            'stage': LogValue.token('salt_read'),
            'errorRuntimeType': LogValue.errorType(error),
          },
          // Never retain server text or FormatException's malformed salt input.
          error: FailureDiagnostic(
            reason: 'salt_read_failed',
            errorCode: error is LoggableError
                ? error.errorCode
                : diagnostic.errorCode,
            providerCode: diagnostic.providerCode,
          ),
          stackTrace: stackTrace,
        );
      }
      _lastError = 'Failed to get encryption data';
      rethrow;
    }
  }

  Future<SyncEncryptionIdentityOperation> captureOperation(
    RemoteWipeAuthority authority,
  ) async {
    try {
      final owner = _ownershipGuard.requireOwnedAuthenticatedPartition();
      if (authority.session?.user.id != owner) {
        throw const SyncAuthContextChanged();
      }
      final operation = SyncEncryptionIdentityOperation._(
        this,
        authority,
        owner,
      );
      await serializeSyncKeyMaterialMutation(_secureStorage, () async {
        operation._snapshot = await _snapshot(operation);
      });
      operation.requireCurrent();
      return operation;
    } catch (error, stackTrace) {
      await authority.close();
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  Future<_IdentitySnapshot> _snapshot(
    SyncEncryptionIdentityOperation operation, {
    bool compare = false,
  }) async {
    Future<String?> read(String key) {
      operation.requireCurrent();
      return compare
          ? readSyncIdentityComparison(
              _secureStorage,
              key,
              requireCurrent: operation.requireCurrent,
            )
          : _secureStorage.read(key);
    }

    final journal = await read(_keyPendingEncryptionIdentity);
    final generationRaw = await read(_keyResetGeneration);
    operation.requireCurrent();
    final generation = CloudAccountStateService.parseStoredResetGeneration(
      generationRaw,
    );
    final wipeRaw = await read(_keyPendingRemoteWipe);
    operation.requireCurrent();
    return (
      journal: journal,
      generation: generation,
      pendingWipe: CloudAccountStateService.parsePendingRemoteWipe(wipeRaw),
    );
  }

  Future<void> _requireSnapshot(
    SyncEncryptionIdentityOperation operation,
    _IdentitySnapshot expected,
  ) async {
    if (!identical(operation._store, this) ||
        await _snapshot(operation, compare: true) != expected) {
      throw const SyncAuthContextChanged();
    }
    operation.requireCurrent();
  }

  /// Persist the exact proposed tuple before dispatching the owner-bound RPC.
  Future<String?> storeEncryptionIdentity({
    required SyncEncryptionIdentityOperation operation,
    required Uint8List salt,
    required String verifierCiphertext,
    required String verifierNonce,
  }) async {
    operation.requireCurrent();
    if (!identical(operation._store, this)) {
      throw const SyncAuthContextChanged();
    }
    final staged = (
      salt: base64Encode(salt),
      ciphertext: verifierCiphertext,
      nonce: verifierNonce,
    );
    final snapshot = operation._snapshot;
    final existing = _readJournal(snapshot.journal);
    if (existing != null && existing.pending != staged) {
      const error =
          'A previous encryption setup is awaiting confirmation. '
          'Retry with the same passphrase.';
      operation.requireCurrent();
      _lastError = error;
      return error;
    }
    if (existing != null) {
      return _commitPendingEncryptionIdentity(operation, existing);
    }

    AppLogger.instance.event(
      LogEvents.syncEncryptionIdentityTrace,
      fields: {'stage': LogValue.token('staging')},
    );
    final raw = jsonEncode({
      'owner': operation.owner,
      'revision': operation._revision,
      'generation':
          snapshot.pendingWipe?.generation ?? snapshot.generation ?? 0,
      if (snapshot.pendingWipe case final wipe?) 'reset_nonce': wipe.nonce,
      'salt': staged.salt,
      'ciphertext': staged.ciphertext,
      'nonce': staged.nonce,
    });
    try {
      await serializeSyncKeyMaterialMutation(_secureStorage, () async {
        await _requireSnapshot(operation, snapshot);
        await _write(operation, _keyPendingEncryptionIdentity, raw);
      });
    } on SyncAuthContextChanged {
      rethrow;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncEncryptionIdentityFailed,
        fields: {'stage': LogValue.token('staging')},
        error: error,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      const message = 'Failed to stage encryption identity safely';
      operation.requireCurrent();
      _lastError = message;
      return message;
    }
    return _commitPendingEncryptionIdentity(operation, (
      raw: raw,
      pending: staged,
    ));
  }

  Future<({Uint8List salt, String verifierCiphertext, String verifierNonce})?>
  getPendingEncryptionIdentity({
    SyncEncryptionIdentityOperation? operation,
  }) async {
    if (currentUser == null) return null;
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    operation?.requireCurrent();
    final raw = operation == null
        ? await _secureStorage.read(_keyPendingEncryptionIdentity)
        : operation._snapshot.journal;
    final pending = _readJournal(raw)?.pending;
    if (pending == null) return null;
    return (
      salt: Uint8List.fromList(base64Decode(pending.salt)),
      verifierCiphertext: pending.ciphertext,
      verifierNonce: pending.nonce,
    );
  }

  Future<String?> retryPendingEncryptionIdentity(
    SyncEncryptionIdentityOperation operation,
  ) async {
    operation.requireCurrent();
    final existing = _readJournal(operation._snapshot.journal);
    if (existing == null) return 'No pending encryption identity to retry';
    return _commitPendingEncryptionIdentity(operation, existing);
  }

  _Journal? _readJournal(String? raw) {
    if (raw == null) return null;
    final pending = _parsePendingEncryptionIdentity(raw);
    if (pending == null) {
      throw StateError('Invalid pending encryption identity state');
    }
    return (raw: raw, pending: pending);
  }

  /// Owns Settings recovery and the storage-specific comparison policy.
  Future<Future<bool> Function()?> captureMalformedPendingIdentity(
    SecureStorageService storage,
    SyncEncryptionService encryption, {
    required bool Function() isCurrent,
    required void Function() onMutation,
  }) async {
    final owner = _supabase.auth.currentSession?.user.id;
    if (!identical(_secureStorage, storage) ||
        owner == null ||
        owner != storage.localDataIdentity.userId) {
      return null;
    }
    void check() {
      if (!isCurrent() || !hasBoundSyncKeyStorage(encryption, storage)) {
        throw const SyncStorageDeleteRefused();
      }
    }

    final compare = supportsSyncIdentityComparisonReads(storage);
    check();
    final raw = await storage.read(_keyPendingEncryptionIdentity);
    check();
    if (raw == null || _parsePendingEncryptionIdentity(raw) != null) {
      return null;
    }
    Future<(String?, String?, String?)> readSlots() async {
      Future<String?> read(String key) {
        check();
        return storage.read(key);
      }

      final (current, legacy, salt) = syncKeyMaterialStorageSlots;
      return (await read(current), await read(legacy), await read(salt));
    }

    final slots = compare ? await readSlots() : null;
    check();

    Future<void> delete(String key) async {
      check();
      await withSyncStorageDeleteVeto(storage, () {
        check();
        onMutation();
      }, () => storage.delete(key));
      check();
    }

    Future<bool> discard() async {
      if (compare) {
        final liveSlots = await readSlots();
        check();
        if (liveSlots != slots) return false;
      }
      check();
      final liveRaw = await storage.read(_keyPendingEncryptionIdentity);
      check();
      if (compare
          ? liveRaw != raw
          : liveRaw == null ||
                _parsePendingEncryptionIdentity(liveRaw) != null) {
        return false;
      }
      await delete(_keyPendingEncryptionIdentity);
      final remaining = await storage.read(_keyPendingEncryptionIdentity);
      check();
      if (remaining != null) {
        throw StateError('Malformed pending identity remains after deletion');
      }
      await clearSyncKeyForSettingsDiscard(
        encryption,
        storage,
        guardedDelete: delete,
        joinQueue: !compare,
      );
      check();
      return true;
    }

    return () async {
      if (!compare) return discard();
      var discarded = false;
      await serializeSyncKeyMaterialMutation(storage, () async {
        discarded = await discard();
      });
      return discarded;
    };
  }

  _PendingIdentity? _parsePendingEncryptionIdentity(String raw) {
    try {
      final json = jsonDecode(raw);
      if (json is! Map<String, dynamic>) {
        throw const FormatException('invalid pending identity');
      }
      final salt = json['salt'];
      final ciphertext = json['ciphertext'];
      final nonce = json['nonce'];
      if (salt is! String ||
          ciphertext is! String ||
          nonce is! String ||
          ciphertext.isEmpty ||
          nonce.isEmpty) {
        throw const FormatException('invalid pending identity');
      }
      final decodedSalt = base64Decode(salt);
      if (decodedSalt.length != 16 && decodedSalt.length != 32) {
        throw const FormatException('invalid pending salt');
      }
      return (salt: salt, ciphertext: ciphertext, nonce: nonce);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncStateValidationFailed,
        fields: {
          'stateType': LogValue.token('pending_encryption_identity'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      return null;
    }
  }

  Future<String?> _commitPendingEncryptionIdentity(
    SyncEncryptionIdentityOperation operation,
    _Journal journal,
  ) async {
    final userId = operation.owner;
    final pending = journal.pending;
    var expected = (
      journal: journal.raw,
      generation: operation._snapshot.generation,
      pendingWipe: operation._snapshot.pendingWipe,
    );
    final metadata = jsonDecode(journal.raw) as Map<String, dynamic>;
    final generation = metadata['generation'];
    final resetNonce = metadata['reset_nonce'];
    const unconfirmed =
        'Encryption identity confirmation is pending. Retry setup '
        'with the same passphrase.';
    String pendingConfirmation([
      _IdentityConfirmation result = _IdentityConfirmation.pending,
    ]) {
      operation.requireCurrent();
      final message = result == _IdentityConfirmation.conflict
          ? 'Existing encryption identity cannot be replaced'
          : unconfirmed;
      _lastError = message;
      return message;
    }

    Future<void> requireExpected() => serializeSyncKeyMaterialMutation(
      _secureStorage,
      () => _requireSnapshot(operation, expected),
    );

    await requireExpected();
    final localGeneration = expected.generation ?? 0;
    final wipe = expected.pendingWipe;
    final targetGeneration = wipe?.generation ?? localGeneration;
    if (metadata['owner'] != userId ||
        metadata['revision'] is! String ||
        (resetNonce != null && resetNonce is! String) ||
        generation is! int ||
        generation != targetGeneration ||
        (wipe != null && resetNonce != wipe.nonce)) {
      // Old journals have no local owner proof. Reconcile only an authenticated
      // exact match on the captured generation, without sending the legacy tuple.
      if (metadata.containsKey('owner') ||
          await _serverEncryptionIdentityState(
                operation,
                pending,
                targetGeneration,
                reportMismatch: true,
              ) !=
              _IdentityConfirmation.confirmed) {
        return pendingConfirmation();
      }
    } else {
      if (wipe != null && wipe.blobCleanupPending) {
        if (!await _completePendingBlobCleanup(
          userId,
          wipe,
          authority: operation._authority,
          checkSnapshot: () => _requireSnapshot(operation, expected),
        )) {
          operation.requireCurrent();
          const message =
              'Attachment cleanup must complete before encryption setup';
          _lastError = message;
          return message;
        }
        operation.requireCurrent();
        expected = (
          journal: journal.raw,
          generation: expected.generation,
          pendingWipe: (
            generation: wipe.generation,
            nonce: wipe.nonce,
            blobCleanupPending: false,
          ),
        );
      }
      final committed = await _sendIdentity(
        operation,
        pending,
        targetGeneration,
        resetNonce as String?,
        expected,
      );
      if (committed != _IdentityConfirmation.confirmed) {
        return pendingConfirmation(committed);
      }
    }
    try {
      await _finalizeIdentity(operation, pending, targetGeneration, expected);
    } on SyncAuthContextChanged {
      rethrow;
    } catch (error, stackTrace) {
      operation.requireCurrent();
      AppLogger.instance.event(
        LogEvents.syncEncryptionIdentityDegraded,
        fields: {'stage': LogValue.token('post_commit_cache')},
        error: error.runtimeType,
        stackTrace: stackTrace,
      );
      return pendingConfirmation();
    }
    operation.requireCurrent();
    AppLogger.instance.event(LogEvents.syncEncryptionIdentityOk);
    _lastError = null;
    return null;
  }

  Future<_IdentityConfirmation> _sendIdentity(
    SyncEncryptionIdentityOperation operation,
    _PendingIdentity pending,
    int generation,
    String? resetNonce,
    _IdentitySnapshot expected,
  ) async {
    late final Stream<SyncEncryptionIdentityDenied?> response;
    await serializeSyncKeyMaterialMutation(_secureStorage, () async {
      await _requireSnapshot(operation, expected);
      // Dispatch in this FIFO turn. The stream observes the RPC immediately
      // and buffers its result or original error until the turn ends.
      response = Stream.fromFuture(
        _commitIdentity(operation, pending, generation, resetNonce),
      );
    });
    try {
      final refusal = await response.single;
      operation.requireCurrent();
      if (refusal == null) return _IdentityConfirmation.confirmed;
      _lastError = refusal.feedbackCode;
      throw refusal;
    } on SyncEncryptionIdentityDenied {
      // The controller owns the single terminal refusal report.
      rethrow;
    } on SyncAuthContextChanged {
      rethrow;
    } catch (error, stackTrace) {
      operation.requireCurrent();
      // An absent endpoint must preserve the proposal and fail closed.
      final unavailable =
          error is PostgrestException &&
          (error.code == 'PGRST202' ||
              error.code == '42883' ||
              error.code == 'PT503');
      final result = unavailable
          ? _IdentityConfirmation.pending
          : await _serverEncryptionIdentityState(
              operation,
              pending,
              generation,
            );
      operation.requireCurrent();
      AppLogger.instance.event(
        LogEvents.syncEncryptionIdentityDegraded,
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.syncCloudReadFailed,
          ),
          'stage': LogValue.token(
            result == _IdentityConfirmation.confirmed
                ? 'rpc_reconciled'
                : 'commit_confirmation',
          ),
        },
        error: error.runtimeType,
        stackTrace: stackTrace,
      );
      return result;
    }
  }

  Future<SyncEncryptionIdentityDenied?> _commitIdentity(
    SyncEncryptionIdentityOperation operation,
    _PendingIdentity pending,
    int generation,
    String? resetNonce,
  ) => _boundedAuthWrite(() async {
    operation.requireCurrent();
    try {
      await _supabase
          .rpc<void>(
            'initialize_own_sync_encryption_v3',
            params: {
              'p_expected_owner': operation.owner,
              'p_expected_generation': generation,
              'p_encryption_salt': pending.salt,
              'p_verifier_ciphertext': pending.ciphertext,
              'p_verifier_nonce': pending.nonce,
              if (resetNonce != null) ...{
                'p_reset_nonce': resetNonce,
                'p_reset_generation': generation,
              },
            },
          )
          .setHeader(
            'Authorization',
            'Bearer ${operation._authority.session!.accessToken}',
          );
      return null;
    } on PostgrestException catch (error) {
      if (error.code != '42501') rethrow;
      return _identityDenied(error);
    }
  }, operationName: 'identity_commit');

  Future<void> _finalizeIdentity(
    SyncEncryptionIdentityOperation operation,
    _PendingIdentity pending,
    int generation,
    _IdentitySnapshot expected,
  ) => serializeSyncKeyMaterialMutation(_secureStorage, () async {
    await _requireSnapshot(operation, expected);
    await _write(operation, _keyEncryptionSalt, pending.salt);
    await _requireSnapshot(operation, expected);
    await _write(operation, _keyResetGeneration, generation.toString());
    expected = (
      journal: expected.journal,
      generation: generation,
      pendingWipe: expected.pendingWipe,
    );
    if (expected.pendingWipe != null) {
      await _requireSnapshot(operation, expected);
      await _delete(operation, _keyPendingRemoteWipe);
      expected = (
        journal: expected.journal,
        generation: generation,
        pendingWipe: null,
      );
    }
    await _requireSnapshot(operation, expected);
    await _delete(operation, _keyPendingEncryptionIdentity);
    operation.requireCurrent();
  });

  Future<void> _write(
    SyncEncryptionIdentityOperation operation,
    String key,
    String value,
  ) => withSyncStorageWriteVeto(
    _secureStorage,
    operation.requireCurrent,
    () => _secureStorage.write(key, value),
  );

  Future<void> _delete(SyncEncryptionIdentityOperation operation, String key) =>
      withSyncStorageDeleteVeto(
        _secureStorage,
        operation.requireCurrent,
        () => _secureStorage.delete(key),
      );

  Future<_IdentityConfirmation> _serverEncryptionIdentityState(
    SyncEncryptionIdentityOperation operation,
    _PendingIdentity pending,
    int generation, {
    bool reportMismatch = false,
  }) async {
    _IdentityConfirmation unmatched(_IdentityConfirmation result) {
      if (reportMismatch) {
        AppLogger.instance.event(
          LogEvents.syncEncryptionIdentityDegraded,
          fields: {'stage': LogValue.token('legacy_reconciliation_mismatch')},
        );
      }
      return result;
    }

    try {
      final profile = await _boundedAuthRead(() {
        operation.requireCurrent();
        return _supabase
            .from('user_sync_profiles')
            .select(
              'encryption_salt, is_deleted, reset_generation, '
              'verifier_ciphertext, verifier_nonce',
            )
            .eq('id', operation.owner)
            .maybeSingle()
            .setHeader(
              'Authorization',
              'Bearer ${operation._authority.session!.accessToken}',
            );
      }, operationName: 'identity_reconciliation');
      operation.requireCurrent();
      if (profile == null || profile['reset_generation'] != generation) {
        return unmatched(_IdentityConfirmation.pending);
      }
      final salt = profile['encryption_salt'];
      if (profile['is_deleted'] != true &&
          salt == pending.salt &&
          profile['verifier_ciphertext'] == pending.ciphertext &&
          profile['verifier_nonce'] == pending.nonce) {
        return _IdentityConfirmation.confirmed;
      }
      final verify = reportMismatch ? null : operation._verifyPeer;
      if (verify != null &&
          profile['is_deleted'] == false &&
          salt == pending.salt &&
          await verify(
            EncryptedSyncData(
              encryptedContent: profile['verifier_ciphertext'] as String,
              nonce: profile['verifier_nonce'] as String,
            ),
          )) {
        return _IdentityConfirmation.confirmed;
      }
      return unmatched(
        profile['is_deleted'] == true ||
                (salt is String && salt.trim().isNotEmpty)
            ? _IdentityConfirmation.conflict
            : _IdentityConfirmation.pending,
      );
    } on SyncAuthContextChanged {
      rethrow;
    } catch (error) {
      operation.requireCurrent();
      AppLogger.instance.event(
        LogEvents.syncEncryptionIdentityDegraded,
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.syncCloudReadFailed,
          ),
          'stage': LogValue.token('reconciliation_query'),
        },
        error: error.runtimeType,
      );
      return _IdentityConfirmation.pending;
    }
  }

  /// Persist the passphrase verifier (ciphertext + nonce) on the user's
  /// profile. Returns an error instead of allowing setup to complete without
  /// a durable verifier.
  Future<String?> storeVerifier({
    required String ciphertext,
    required String nonce,
  }) async {
    final userId = currentUser?.id;
    if (userId == null) {
      const error = 'Cannot store verifier - no current user';
      AppLogger.instance.event(
        LogEvents.syncEncryptionIdentityBlocked,
        fields: {
          'stage': LogValue.token('verifier_store'),
          'reason': LogValue.token('not_authenticated'),
        },
      );
      _lastError = error;
      return error;
    }
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    try {
      await _boundedAuthWrite(
        () => _supabase
            .from('user_sync_profiles')
            .update({
              'verifier_ciphertext': ciphertext,
              'verifier_nonce': nonce,
              'updated_at': DateTime.now().toIso8601String(),
            })
            .eq('id', userId),
        operationName: 'verifier_write',
      );
      final stored = await _boundedAuthRead(
        () => _supabase
            .from('user_sync_profiles')
            .select('verifier_ciphertext, verifier_nonce')
            .eq('id', userId)
            .maybeSingle(),
        operationName: 'verifier_confirmation',
      );
      if (stored == null) {
        throw StateError('encryption profile is missing');
      }
      if (stored['verifier_ciphertext'] != ciphertext ||
          stored['verifier_nonce'] != nonce) {
        throw StateError('passphrase verifier write could not be verified');
      }
      AppLogger.instance.event(
        LogEvents.syncEncryptionIdentityOk,
        fields: {'stage': LogValue.token('verifier_store')},
      );
      _lastError = null;
      return null;
    } on BoundedRemoteTimeout {
      // Reported by the bounded operation; callers must retain UNKNOWN.
      rethrow;
    } catch (e, stackTrace) {
      final error = 'Failed to store passphrase verifier: $e';
      AppLogger.instance.event(
        LogEvents.syncEncryptionIdentityFailed,
        fields: {'stage': LogValue.token('verifier_store')},
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      _lastError = error;
      return error;
    }
  }

  /// Read the passphrase verifier from the user's profile, if present.
  /// Returns null if the columns are missing on the server (older schema)
  /// or if the row exists but has no verifier yet.
  Future<({String ciphertext, String nonce})?> getVerifier() async {
    final userId = currentUser?.id;
    if (userId == null) return null;
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    final refusal = await bootstrapRefusal();
    if (refusal != null) throw refusal;
    try {
      final response = await _boundedAuthRead(
        () => _supabase
            .from('user_sync_profiles')
            .select('verifier_ciphertext, verifier_nonce')
            .eq('id', userId)
            .maybeSingle(),
        operationName: 'verifier_read',
      );
      if (response == null) return null;
      final ct = response['verifier_ciphertext'] as String?;
      final nonce = response['verifier_nonce'] as String?;
      if (ct == null || nonce == null) return null;
      return (ciphertext: ct, nonce: nonce);
    } on PostgrestException catch (error) {
      // Only confirmed absent verifier columns permit legacy item-decrypt
      // verification. Availability and permission failures must reach the
      // unlock owner without consuming a passphrase attempt. The bounded
      // read owns failure diagnostics for every propagated error.
      if (error.code != '42703' && error.code != 'PGRST204') rethrow;
      AppLogger.instance.event(
        LogEvents.syncEncryptionIdentityDegraded,
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.boundedOperationFailed,
          ),
          'stage': LogValue.token('verifier_read'),
          'reason': LogValue.token('legacy_schema'),
        },
      );
      return null;
    }
  }
}
