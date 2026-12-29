// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/config/supabase_providers.dart';
import '../../core/local_data/local_data_identity.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../subscription/subscription_providers.dart';
import '../storage/secure_storage_service.dart';
import '../storage/secure_storage_provider.dart';
import 'sync_auth_service.dart';
import 'sync_scheduler_consent.dart';
import 'sync_encryption_service.dart';
import 'sync_identity_guard.dart';
import 'sync_providers.dart';

import 'bounded_postgrest.dart';
import '../../features/settings/data/providers/settings_sync_controller.dart';

part 'api_key_sync_reconciliation.dart';

/// Outcomes preserve conflicts separately from ordinary sync failures.
enum ApiKeyPushResult {
  pushed,
  pulled,
  unchanged,
  conflict,
  failed,
  blocked,
  unknown,
}

/// A reviewed whole-map choice. Neither choice authorizes later edits.
enum ApiKeyConflictChoice { local, remote }

/// Nonsecret review state. The private binding never contains a remote key.
class ApiKeySyncConflict {
  ApiKeySyncConflict._(
    this._binding,
    this.remoteRevision,
    Set<String> localProviders,
    Set<String> remoteProviders,
  ) : localProviders = Set.unmodifiable(localProviders),
      remoteProviders = Set.unmodifiable(remoteProviders);
  final String _binding;

  /// Revision that was read for this review.
  final int remoteRevision;

  /// Provider identifiers present locally; contains no key values.
  final Set<String> localProviders;

  /// Provider identifiers present remotely; contains no key values.
  final Set<String> remoteProviders;
}

/// Reconciles whole API-key maps against the last agreed account generation.
class ApiKeySyncService {
  final SyncTimeouts _timeouts;
  final SyncEncryptionService _encryption;
  final SyncAuthService _auth;
  final SecureStorageService _storage;
  final SupabaseClient _supabase;
  final bool Function() _canWrite;
  final void Function(ApiKeySyncConflict?)? _onConflict;
  final void Function()? _onImported;
  final void Function()? _onConsentReadFailure;
  late final SyncIdentityGuard _ownershipGuard;
  ApiKeySyncConflict? _conflict;

  /// Create an account-bound key reconciler with optional outcome hooks.
  ApiKeySyncService({
    required SyncEncryptionService encryption,
    required SyncAuthService auth,
    required SecureStorageService storage,
    SupabaseClient? supabase,
    bool Function()? canWrite,
    SyncIdentityGuard? ownershipGuard,
    void Function(ApiKeySyncConflict?)? onConflict,
    void Function()? onImported,
    void Function()? onConsentReadFailure,
    SyncTimeouts timeouts = const SyncTimeouts(),
  }) : _timeouts = timeouts,
       _encryption = encryption,
       _auth = auth,
       _storage = storage,
       _supabase = supabase ?? backendClient(),
       _canWrite = canWrite ?? (() => true),
       _onConflict = onConflict,
       _onImported = onImported,
       _onConsentReadFailure = onConsentReadFailure {
    _ownershipGuard =
        ownershipGuard ??
        SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _supabase.auth.currentUser?.id,
        );
  }

  /// Last unresolved review state for this service instance.
  ApiKeySyncConflict? get conflict => _conflict;

  /// Compatibility wrapper: false includes unchanged, blocked and conflict.
  Future<bool> pushApiKeys({bool force = false}) async {
    final result = await pushApiKeysWithResult(force: force);
    return result == ApiKeyPushResult.pushed ||
        result == ApiKeyPushResult.pulled;
  }

  /// Reconcile both ways. Force never bypasses agreement or review checks.
  Future<ApiKeyPushResult> pushApiKeysWithResult({bool force = false}) =>
      reconcile();

  /// Reconcile without uploading; conflicts return false.
  Future<bool> pullApiKeys() async {
    final result = await reconcile(pullOnly: true);
    return result == ApiKeyPushResult.pulled ||
        result == ApiKeyPushResult.unchanged;
  }

  /// Serialize reconciliation for this account partition.
  Future<ApiKeyPushResult> reconcile({bool pullOnly = false}) =>
      _serialized(() => _reconcile(pullOnly: pullOnly));

  /// Apply a choice only if its revision and local snapshot still match.
  Future<ApiKeyPushResult> resolveConflict(
    ApiKeySyncConflict reviewed,
    ApiKeyConflictChoice choice,
  ) => _serialized(() => _reconcile(reviewed: reviewed, choice: choice));

  Future<T> _serialized<T>(Future<T> Function() operation) async {
    final scope = _ownershipGuard.identity.namespace;
    final previous = _reconciliationQueues[scope] ?? Future<void>.value();
    final release = Completer<void>();
    _reconciliationQueues[scope] = release.future;
    await previous;
    try {
      return await operation();
    } finally {
      release.complete();
      if (identical(_reconciliationQueues[scope], release.future)) {
        unawaited(_reconciliationQueues.remove(scope));
      }
    }
  }

  void _publish(ApiKeySyncConflict? value) {
    _conflict = value;
    _onConflict?.call(value);
  }

  Future<ApiKeyPushResult?> _deviceConsentFailure() async {
    final consent = await readDeviceSyncConsent(
      () async => await _auth.isSyncEnabled() ? 'true' : 'false',
      'api_key_sync',
      diagnosticScope: _storage,
    );
    if (!consent.readable) {
      _onConsentReadFailure?.call();
      return ApiKeyPushResult.failed;
    }
    return consent.value == 'true' ? null : _blocked('device_sync_disabled');
  }

  /// Inspect whether an enabled account has a remote key payload.
  Future<bool> hasCloudApiKeys() async {
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    if (!_encryption.isInitialized || await _deviceConsentFailure() != null) {
      return false;
    }
    try {
      final profile = await _readProfile();
      return profile?['encrypted_api_keys'] != null;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncPullFailed,
        fields: {'entity': LogValue.token('api_key')},
      );
      return false;
    }
  }

  Future<Map<String, dynamic>?> _readProfile() => boundedRemoteCall(
    () => _supabase
        .from('user_sync_profiles')
        .select(
          'encrypted_api_keys, api_keys_nonce, api_keys_revision, reset_generation, encryption_salt',
        )
        .eq('id', _ownershipGuard.requireOwnedAuthenticatedPartition())
        .maybeSingle(),
    event: LogEvents.syncPullTimedOut,
    within: _timeouts.read,
  );
}

/// Provider for API key sync service
final apiKeySyncServiceProvider = Provider<ApiKeySyncService>((ref) {
  ref.watch(syncEncryptionProvider);
  final encryption = ref.read(syncEncryptionProvider.notifier);
  final auth = ref.watch(syncAuthProvider);
  final storage = ref.watch(secureStorageProvider);

  final publishConflict = ref
      .watch(apiKeySyncConflictProvider.notifier)
      .publisher;
  return ApiKeySyncService(
    onConflict: publishConflict,
    onConsentReadFailure: () =>
        ref.read(syncServiceProvider).reportDeviceConsentReadFailure(),
    onImported: () =>
        ref.read(settingsSyncControllerProvider).invalidateApiKeyConsumers(),
    encryption: encryption,
    auth: auth,
    storage: storage,
    ownershipGuard: ref.watch(syncIdentityGuardProvider),
    canWrite: () => ref.read(syncAccessProvider),
  );
});

/// Account changes rebuild this signal independently of settings sync results.
final apiKeySyncConflictProvider =
    NotifierProvider<ApiKeySyncConflictNotifier, ApiKeySyncConflict?>(
      ApiKeySyncConflictNotifier.new,
    );

/// Mutable state with the existing identity-based notification contract.
class ApiKeySyncConflictNotifier extends Notifier<ApiKeySyncConflict?> {
  late void Function(ApiKeySyncConflict?) _publisher;

  /// Captures publication for the current account-bound provider build.
  void Function(ApiKeySyncConflict?) get publisher => _publisher;

  @override
  ApiKeySyncConflict? build() {
    ref.watch(syncIdentityGuardProvider);
    // StateProvider replaced its controller on rebuild. A Notifier retains its
    // instance, so callbacks from the retired service need a build-owned fence
    // to keep late results out of the replacement account's signal.
    var active = true;
    ref.onDispose(() => active = false);
    _publisher = (value) {
      // StateController rejected use after disposal in checked builds. In
      // release it had no remaining listeners, so it could not publish into
      // the replacement controller. Preserve both sides of that contract.
      assert(() {
        if (!active) {
          throw StateError('API-key conflict publisher has been retired');
        }
        return true;
      }());
      if (active) state = value;
    };
    return null;
  }

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  ApiKeySyncConflict? get state => super.state;

  @override
  set state(ApiKeySyncConflict? value) => super.state = value;

  @override
  bool updateShouldNotify(
    ApiKeySyncConflict? previous,
    ApiKeySyncConflict? next,
  ) => !identical(previous, next);
}
