// SPDX-License-Identifier: MIT
part of 'sync_auth_service.dart';

extension _GenerationReconciliationAuth on SyncAuthService {
  Future<void> _adoptReconciliationIdentity(
    SyncGenerationReauthenticationIdentity identity, {
    required bool resumingMaintenance,
    bool validateOnly = false,
  }) async {
    final evidence = _AuthSessionEvidence(this);
    void requireCurrent() {
      evidence.requireCurrent();
      if (resumingMaintenance) {
        if (!isQuiescentMaintenanceOwned(_ownershipGuard.identity)) {
          throw const LocalDataWorkAdmissionException();
        }
        _ownershipGuard.requirePartitionOwnerDuringSameIdentityTransition();
      } else {
        _ownershipGuard.requireOwnedAuthenticatedPartition();
      }
    }

    try {
      requireCurrent();
      final userId = evidence.session?.user.id;
      if (userId == null) throw StateError('Not logged in');
      if (!await bootstrapCiphertextSession()) {
        throw StateError('Sync encryption upgrade is active on another device');
      }
      requireCurrent();
      final currentGeneration = await getStoredResetGeneration();
      requireCurrent();
      final pendingIdentity = await _secureStorage.read(
        SyncAuthService._keyPendingEncryptionIdentity,
      );
      requireCurrent();
      final pendingWipe = await _secureStorage.read(
        SyncAuthService._keyPendingRemoteWipe,
      );
      requireCurrent();
      if (currentGeneration != identity.fromGeneration &&
          !(resumingMaintenance &&
              !validateOnly &&
              currentGeneration == identity.toGeneration)) {
        throw StateError('Local sync reset generation changed');
      }
      final response = await _boundedAuthRead(
        () => _supabase
            .from('user_sync_profiles')
            .select('encryption_salt, is_deleted, reset_generation')
            .eq('id', userId)
            .maybeSingle(),
        operationName: 'generation_reconciliation_profile',
      );
      requireCurrent();
      if (await _classifySyncProfile(response) !=
          _SyncProfileStatus.existingUser) {
        throw StateError('Sync encryption profile is unavailable');
      }
      requireCurrent();
      final saltString = response!['encryption_salt'] as String;
      final generation = (response['reset_generation'] as num?)?.toInt() ?? 0;
      if (generation != identity.toGeneration ||
          saltString != base64Encode(identity.salt)) {
        throw StateError('Remote sync reset generation changed');
      }
      if (validateOnly) return;
      await serializeSyncKeyMaterialMutation(_secureStorage, () async {
        Future<void> check() async {
          requireCurrent();
          Future<String?> compare(String key) => readSyncIdentityComparison(
            _secureStorage,
            key,
            requireCurrent: requireCurrent,
          );
          final generation =
              CloudAccountStateService.parseStoredResetGeneration(
                await compare(SyncAuthService._keyResetGeneration),
              );
          final journal = await compare(
            SyncAuthService._keyPendingEncryptionIdentity,
          );
          final wipe = await compare(SyncAuthService._keyPendingRemoteWipe);
          requireCurrent();
          if (generation != currentGeneration ||
              journal != pendingIdentity ||
              wipe != pendingWipe) {
            throw const SyncAuthContextChanged();
          }
        }

        await check();
        await withSyncStorageWriteVeto(
          _secureStorage,
          requireCurrent,
          () => _secureStorage.write(
            SyncAuthService._keyEncryptionSalt,
            saltString,
          ),
        );
        await check();
        await withSyncStorageWriteVeto(
          _secureStorage,
          requireCurrent,
          () => _secureStorage.write(
            SyncAuthService._keyResetGeneration,
            generation.toString(),
          ),
        );
        requireCurrent();
      });
    } finally {
      await evidence.close();
    }
  }
}

/// Opaque session freshness retained through an owned provider rebuild.
/// The token itself never leaves this value owner; A -> B -> A remains stale.
final class SyncGenerationMaintenanceAuthority {
  SyncGenerationMaintenanceAuthority._(SupabaseClient client)
    : _client = client,
      _session = client.auth.currentSession {
    _subscription = client.auth.onAuthStateChange.listen((state) {
      if (!_matches(state.session)) _invalidated = true;
    });
  }
  final SupabaseClient _client;
  final Session? _session;
  late final StreamSubscription<AuthState> _subscription;
  bool _invalidated = false;
  bool _closed = false;
  bool _matches(Session? session) =>
      _session != null &&
      session?.user.id == _session!.user.id &&
      session?.accessToken == _session!.accessToken;
  bool isCurrent() =>
      !_closed && !_invalidated && _matches(_client.auth.currentSession);
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _subscription.cancel();
  }
}
