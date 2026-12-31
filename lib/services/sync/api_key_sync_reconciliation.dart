// SPDX-License-Identifier: MIT
part of 'api_key_sync_service.dart';

const _baselineKey = 'api_key_sync_agreement_v1';
const _witnessKey = 'synced_keys_witness_v1';
final _reconciliationQueues = <String?, Future<void>>{};

String _fingerprint(Map<String, String> keys) {
  final names = keys.keys.toList()..sort();
  return sha256
      .convert(
        utf8.encode(
          jsonEncode([
            for (final name in names) [name, keys[name]],
          ]),
        ),
      )
      .toString();
}

final _blockedReasonZoneKey = Object();

/// Capture refusal evidence for this call, including serialized reconciliations.
/// A zone keeps concurrent callers from reading another invocation's reason.
Future<({ApiKeyPushResult outcome, String? blockedReason})>
captureApiKeySyncOutcome(Future<ApiKeyPushResult> Function() operation) async {
  String? reason;
  final outcome = await runZoned(
    operation,
    zoneValues: {_blockedReasonZoneKey: (String value) => reason = value},
  );
  return (outcome: outcome, blockedReason: reason);
}

ApiKeyPushResult _blocked(String reason) {
  final report = Zone.current[_blockedReasonZoneKey] as void Function(String)?;
  report?.call(reason);
  AppLogger.instance.event(
    LogEvents.syncPushBlocked,
    fields: {
      'entityType': LogValue.token('api_key'),
      'apiKeyBlockedReason': LogValue.token(reason),
    },
  );
  return ApiKeyPushResult.blocked;
}

extension _ApiKeyReconciliation on ApiKeySyncService {
  Future<ApiKeyPushResult> _reconcile({
    bool pullOnly = false,
    ApiKeySyncConflict? reviewed,
    ApiKeyConflictChoice? choice,
  }) async {
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    try {
      if (!_encryption.isInitialized) return _blocked('no_encryption_key');
      if (await _deviceConsentFailure() case final failure?) {
        return failure;
      }
      if (!await _auth.ensureCurrentResetGeneration()) {
        return _blocked('generation_not_current');
      }
      final owner = _ownershipGuard.requireOwnedAuthenticatedPartition();
      final generation = await _auth.getStoredResetGeneration();
      if (generation == null) return _blocked('generation_missing');
      final local = await _storage.exportAllApiKeys();
      final localHash = _fingerprint(local);
      final preferences = await LocalDataPreferences.getInstance(
        _ownershipGuard.identity,
      );
      final rawBaseline = preferences.get(_baselineKey);
      final hasLegacyHistory = preferences.containsKey(
        'api_key_sync_last_pushed_hash',
      );
      final profile = await _readProfile();
      if (profile == null) return ApiKeyPushResult.failed;
      final revision = profile['api_keys_revision'] ?? 0;
      final remoteGeneration = profile['reset_generation'] ?? 0;
      if (revision is! int || revision < 0 || remoteGeneration != generation) {
        return ApiKeyPushResult.failed;
      }
      final scope = jsonEncode([owner, generation, profile['encryption_salt']]);
      final witness = sha256.convert(utf8.encode(scope)).toString();
      final witnessed =
          rawBaseline != null && await _storage.read(_witnessKey) == witness;
      final ciphertext = profile['encrypted_api_keys'];
      final nonce = profile['api_keys_nonce'];
      if ((ciphertext == null) != (nonce == null)) {
        return ApiKeyPushResult.failed;
      }
      final remote = ciphertext == null
          ? <String, String>{}
          : await _encryption.decryptApiKeys(
              EncryptedSyncData(
                encryptedContent: ciphertext as String,
                nonce: nonce as String,
              ),
              context: SyncCiphertextContext(
                ownerUserId: owner,
                recordType: 'user_sync_profiles.encrypted_api_keys',
                recordId: owner,
                revision: revision,
              ),
            );
      _storage.validateApiKeyImport(remote);
      final remoteHash = _fingerprint(remote);
      _ownershipGuard.requireOwnedAuthenticatedPartition();
      if (await _deviceConsentFailure() case final failure?) {
        return failure;
      }
      if (!await _auth.ensureCurrentResetGeneration()) {
        return _blocked('generation_not_current');
      }
      if (await _auth.getStoredResetGeneration() != generation) {
        return _blocked('generation_changed');
      }
      final binding = jsonEncode([scope, revision, localHash, remoteHash]);
      Future<void> savePending({bool conflict = false}) async {
        final saved = await preferences.setString(
          _baselineKey,
          jsonEncode({
            'version': 1,
            'scope': scope,
            'pending': true,
            'conflict': conflict,
            'revision': revision,
            'hash': localHash,
          }),
        );
        if (!saved) throw StateError('API-key pending persistence failed');
      }

      Future<ApiKeyPushResult> conflict() async {
        _publish(
          ApiKeySyncConflict._(
            binding,
            revision,
            local.keys.toSet(),
            remote.keys.toSet(),
          ),
        );
        await savePending(conflict: true);
        return ApiKeyPushResult.conflict;
      }

      if (localHash != remoteHash &&
          _fingerprint(await _storage.exportAllApiKeys()) != localHash) {
        return await conflict();
      }

      var importRemote = false;
      var pushLocal = false;
      var agreed = local;
      var merging = false;
      if (reviewed != null) {
        if (reviewed._binding != binding) return await conflict();
        importRemote = choice == ApiKeyConflictChoice.remote;
        pushLocal = choice == ApiKeyConflictChoice.local;
      } else {
        Map<String, dynamic>? baseline;
        if (rawBaseline != null) {
          if (rawBaseline is! String) return await conflict();
          dynamic decoded;
          try {
            decoded = jsonDecode(rawBaseline);
          } on FormatException {
            return await conflict();
          }
          if (decoded is! Map<String, dynamic> ||
              decoded['version'] != 1 ||
              decoded['pending'] == true ||
              decoded['scope'] != scope ||
              decoded['revision'] is! int ||
              decoded['revision'] < 0 ||
              decoded['hash'] is! String ||
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(decoded['hash'] as String) ||
              revision < decoded['revision']) {
            return await conflict();
          }
          baseline = decoded;
        }
        if (localHash != remoteHash) {
          if (!witnessed && local.isEmpty) {
            importRemote = true;
          } else if (baseline == null) {
            if (hasLegacyHistory || remote.isNotEmpty || revision != 0) {
              return await conflict();
            }
            pushLocal = true;
          } else if (!witnessed && remoteHash == baseline['hash']) {
            // Before enrollment, restoring a deleted key once is safer than
            // dropping a missing provider everywhere. Keep local replacements.
            agreed = {...remote, ...local};
            importRemote = _fingerprint(agreed) == remoteHash;
            pushLocal = !importRemote;
            merging = pushLocal && agreed.length > local.length;
          } else {
            final localChanged = localHash != baseline['hash'];
            final remoteChanged = remoteHash != baseline['hash'];
            if (localChanged && remoteChanged) return await conflict();
            importRemote = remoteChanged;
            pushLocal = localChanged;
            if (!importRemote && !pushLocal) return await conflict();
          }
        }
      }
      // Only a key transfer can partially commit. Equal sets keep their old
      // agreement so interrupted enrollment retries without a conflict.
      if (localHash != remoteHash &&
          !(pushLocal && (pullOnly || !_canWrite()))) {
        await savePending();
      }
      var agreedRevision = revision;
      var result = ApiKeyPushResult.unchanged;
      if (pushLocal && localHash != remoteHash) {
        if (pullOnly) return _blocked('pull_only');
        if (!_canWrite()) return _blocked('write_denied');
        final next = revision + 1;
        final encrypted = agreed.isEmpty
            ? null
            : await _encryption.encryptApiKeys(
                agreed,
                context: SyncCiphertextContext(
                  ownerUserId: owner,
                  recordType: 'user_sync_profiles.encrypted_api_keys',
                  recordId: owner,
                  revision: next,
                ),
              );
        _ownershipGuard.requireOwnedAuthenticatedPartition();
        if (!_canWrite()) return _blocked('write_denied');
        if (await _deviceConsentFailure() case final failure?) {
          return failure;
        }
        if (!await _auth.ensureCurrentResetGeneration()) {
          return _blocked('generation_not_current');
        }
        if (await _auth.getStoredResetGeneration() != generation) {
          return _blocked('generation_changed');
        }
        if (_fingerprint(await _storage.exportAllApiKeys()) != localHash) {
          return await conflict();
        }
        final updated = await boundedRemoteCall(
          () => _supabase
              .from('user_sync_profiles')
              .update({
                'encrypted_api_keys': encrypted?.encryptedContent,
                'api_keys_nonce': encrypted?.nonce,
                'api_keys_revision': next,
                'updated_at': DateTime.now().toUtc().toIso8601String(),
              })
              .eq('id', owner)
              .eq('api_keys_revision', revision)
              .eq('reset_generation', generation)
              .select('api_keys_revision'),
          event: LogEvents.syncPushTimedOut,
          within: _timeouts.write,
        );
        if (updated.isEmpty) return await conflict();
        agreedRevision = next;
        result = ApiKeyPushResult.pushed;
      } else if (importRemote && localHash != remoteHash) {
        agreed = remote;
        result = ApiKeyPushResult.pulled;
      }
      _ownershipGuard.requireOwnedAuthenticatedPartition();
      if (await _deviceConsentFailure() case final failure?) {
        return failure;
      }
      if (await _auth.getStoredResetGeneration() != generation) {
        return _blocked('generation_changed');
      }
      final matched = await _storage.compareAndReplaceApiKeys(
        local,
        agreed,
        onAgreed: () async {
          _ownershipGuard.requireOwnedAuthenticatedPartition();
          // Storage is already replaced. Refresh consumers even if recording
          // agreement fails, since old clients must not keep using removed keys.
          if (result == ApiKeyPushResult.pulled || merging) _onImported?.call();
          // Enroll under the key lock. A missing marker can retry next pass
          // without leaving a completed transfer pending.
          try {
            if (!witnessed) await _storage.write(_witnessKey, witness);
            if (await _storage.read(_witnessKey) != witness) {
              throw StateError('API-key agreement witness missing');
            }
          } catch (_) {
            AppLogger.instance.event(
              LogEvents.syncMetadataReconcileDegraded,
              fields: {'entityType': LogValue.token('api_key_witness')},
            );
          }
          _ownershipGuard.requireOwnedAuthenticatedPartition();
          final saved = await preferences.setString(
            _baselineKey,
            jsonEncode({
              'version': 1,
              'scope': scope,
              'revision': agreedRevision,
              'hash': _fingerprint(agreed),
            }),
          );
          if (!saved) throw StateError('API-key agreement persistence failed');
        },
      );
      if (!matched) return localHash == remoteHash ? result : await conflict();
      _publish(null);
      return result;
      // log-hygiene: ignore timeout is reported by boundedRemoteCall
    } on BoundedRemoteTimeout {
      return ApiKeyPushResult.unknown;
    } catch (error) {
      // Deliberately omit the exception: storage/plugin errors can contain keys.
      AppLogger.instance.event(
        LogEvents.syncPushFailed,
        fields: {'entity': LogValue.token('api_key')},
      );
      return ApiKeyPushResult.failed;
    }
  }
}
