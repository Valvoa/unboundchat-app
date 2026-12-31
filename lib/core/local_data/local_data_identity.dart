// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../async/bounded.dart';
import '../config/interaction_budgets.dart';
import '../errors/exceptions.dart';
import '../storage/shared_secure_storage.dart';

enum LocalDataIdentityKind { guest, authenticated }

/// Immutable identity for one physically isolated local-data partition.
///
/// The raw Supabase user id is retained for exact in-memory ownership checks
/// and persisted only in the platform's encrypted credential store so startup
/// can reopen the right partition. Filesystem and account-scoped storage names
/// use [namespace], a deterministic domain-separated SHA-256 digest that never
/// embeds the raw id.
@immutable
final class LocalDataIdentity {
  const LocalDataIdentity.guest()
    : kind = LocalDataIdentityKind.guest,
      userId = null,
      namespace = null;

  factory LocalDataIdentity.authenticated(String userId) {
    if (userId.isEmpty) {
      throw ArgumentError.value(userId, 'userId', 'must not be empty');
    }
    final digest = sha256.convert(
      utf8.encode('unboundchat-local-data-identity-v1\u0000$userId'),
    );
    return LocalDataIdentity._authenticated(
      userId: userId,
      namespace: digest.toString(),
    );
  }

  const LocalDataIdentity._authenticated({
    required this.userId,
    required this.namespace,
  }) : kind = LocalDataIdentityKind.authenticated;

  final LocalDataIdentityKind kind;
  final String? userId;

  /// Full non-reversible namespace used in physical local-data names.
  /// Guest deliberately has no namespace so legacy names remain unchanged.
  final String? namespace;

  bool get isGuest => kind == LocalDataIdentityKind.guest;
  bool get isAuthenticated => kind == LocalDataIdentityKind.authenticated;

  String get safeLabel =>
      isGuest ? 'guest' : 'authenticated:${namespace!.substring(0, 12)}';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LocalDataIdentity &&
          kind == other.kind &&
          userId == other.userId &&
          namespace == other.namespace;

  @override
  int get hashCode => Object.hash(kind, userId, namespace);

  @override
  String toString() => 'LocalDataIdentity($safeLabel)';
}

/// Namespaces account-owned SharedPreferences without exposing the account ID.
///
/// Guest deliberately retains every legacy key unchanged so existing unsigned
/// data remains available only through the explicit Guest workspace.
String localDataPreferenceKey(LocalDataIdentity identity, String legacyKey) {
  if (identity.isGuest) return legacyKey;
  return 'local_data_account_v1.${identity.namespace}.$legacyKey';
}

/// SharedPreferences view that maps every logical key into one local-data
/// identity while keeping Guest on the exact legacy keys.
final class LocalDataPreferences {
  LocalDataPreferences._(this._preferences, this.identity);

  final SharedPreferences _preferences;
  final LocalDataIdentity identity;

  static Future<LocalDataPreferences> getInstance(
    LocalDataIdentity identity,
  ) async {
    return LocalDataPreferences._(
      await SharedPreferences.getInstance(),
      identity,
    );
  }

  String _key(String logicalKey) =>
      localDataPreferenceKey(identity, logicalKey);

  bool get settingsLost => _preferences.settingsLost;
  Object? get(String key) => _preferences.get(_key(key));
  bool? getBool(String key) => _preferences.getBool(_key(key));
  int? getInt(String key) => _preferences.getInt(_key(key));
  double? getDouble(String key) => _preferences.getDouble(_key(key));
  String? getString(String key) => _preferences.getString(_key(key));
  List<String>? getStringList(String key) =>
      _preferences.getStringList(_key(key));
  bool containsKey(String key) => _preferences.containsKey(_key(key));

  /// Reloads this captured backing store before durable acknowledgement checks.
  Future<void> reload() => _preferences.reload();

  Future<bool> remove(String key) => _preferences.remove(_key(key));
  Future<bool> setBool(String key, bool value) =>
      _preferences.setBool(_key(key), value);
  Future<bool> setInt(String key, int value) =>
      _preferences.setInt(_key(key), value);
  Future<bool> setDouble(String key, double value) =>
      _preferences.setDouble(_key(key), value);
  Future<bool> setString(String key, String value) =>
      _preferences.setString(_key(key), value);
  Future<bool> setStringList(String key, List<String> value) =>
      _preferences.setStringList(_key(key), value);
}

/// Device-wide. Each partition's first saved choice overrides the fallback.
const desktopSettingsLostKey = 'desktop_settings_lost_v1';

extension DesktopSettingsRecovery on SharedPreferences {
  bool get settingsLost => getBool(desktopSettingsLostKey) == true;

  bool requiresUploadConfirmation(LocalDataIdentity identity) =>
      getBool(localDataSyncConfirmationPreferenceKey(identity)) ?? settingsLost;

  Future<void> clearUploadConfirmation(LocalDataIdentity identity) async {
    final key = localDataSyncConfirmationPreferenceKey(identity);
    // Removing the key after a reset would re-arm the gate on every launch.
    if (settingsLost
        ? !await setBool(key, false)
        : !await remove(key) && containsKey(key)) {
      throw StateError('Failed to clear local sync-confirmation gate');
    }
  }
}

/// Testable asynchronous access to the process-wide preferences store.
///
/// The identity parameter does not change the underlying store; it makes an
/// account-bound operation capture its partition before its first await and
/// lets focused tests control completion independently for each identity.
final localDataSharedPreferencesProvider =
    Provider.family<Future<SharedPreferences>, LocalDataIdentity>(
      (_, _) => SharedPreferences.getInstance(),
    );

final localDataPreferencesProvider =
    Provider.family<Future<LocalDataPreferences>, LocalDataIdentity>((
      ref,
      identity,
    ) async {
      final preferences = await ref.watch(
        localDataSharedPreferencesProvider(identity),
      );
      return LocalDataPreferences._(preferences, identity);
    });

abstract interface class LocalDataIdentityPersistence {
  Future<LocalDataIdentity> read();

  Future<void> write(LocalDataIdentity identity);
}

final class SecureStorageLocalDataIdentityPersistence
    implements LocalDataIdentityPersistence {
  SecureStorageLocalDataIdentityPersistence({
    FlutterSecureStorage storage = SharedSecureStorage.standard,
    bool? retryTransientFailures,
    Duration Function(int attempt)? retryDelay,
    @visibleForTesting
    Future<bool> Function(SharedPreferences preferences, String key)?
    legacyPlaintextRemover,
  }) : _storage = storage,
       _retryTransientFailures = retryTransientFailures ?? Platform.isWindows,
       _retryDelay =
           retryDelay ??
           ((attempt) => Duration(milliseconds: 100 * (1 << attempt))),
       _legacyPlaintextRemover =
           legacyPlaintextRemover ??
           ((preferences, key) => preferences.remove(key));

  static const _authenticatedUserIdKey =
      'unboundchat.current_local_data_authenticated_user_id_v1';
  static const _legacyAuthenticatedUserIdKey =
      'local_data_authenticated_user_id_v1';
  static const _maxAttempts = 3;

  final FlutterSecureStorage _storage;
  final bool _retryTransientFailures;
  final Duration Function(int attempt) _retryDelay;
  final Future<bool> Function(SharedPreferences preferences, String key)
  _legacyPlaintextRemover;

  Future<T> _withRetry<T>(Future<T> Function() operation) async {
    if (!_retryTransientFailures) return operation();

    Object? lastError;
    StackTrace? lastStackTrace;
    for (var attempt = 0; attempt < _maxAttempts; attempt++) {
      try {
        return await operation();
      } catch (error, stackTrace) {
        lastError = error;
        lastStackTrace = stackTrace;
        if (attempt < _maxAttempts - 1) {
          await Future<void>.delayed(_retryDelay(attempt));
        }
      }
    }
    Error.throwWithStackTrace(lastError!, lastStackTrace!);
  }

  Future<SharedPreferences> _legacyPreferences() =>
      SharedPreferences.getInstance();

  Future<void> _removeLegacyPlaintext() async {
    final preferences = await _legacyPreferences();
    final removed = await _legacyPlaintextRemover(
      preferences,
      _legacyAuthenticatedUserIdKey,
    );
    if (!removed && preferences.containsKey(_legacyAuthenticatedUserIdKey)) {
      throw StateError('Failed to remove legacy local-data identity plaintext');
    }
  }

  @override
  Future<LocalDataIdentity> read() async {
    final secureUserId = await _withRetry(
      () => _storage.read(key: _authenticatedUserIdKey),
    );
    if (secureUserId != null && secureUserId.isNotEmpty) {
      await _removeLegacyPlaintext();
      return LocalDataIdentity.authenticated(secureUserId);
    }

    final preferences = await _legacyPreferences();
    final legacyUserId = preferences.getString(_legacyAuthenticatedUserIdKey);
    if (legacyUserId == null || legacyUserId.isEmpty) {
      return const LocalDataIdentity.guest();
    }

    // Copy first and delete only after the encrypted write succeeds. A failed
    // credential-store migration leaves the legacy value available to retry.
    await _withRetry(
      () => _storage.write(key: _authenticatedUserIdKey, value: legacyUserId),
    );
    await _removeLegacyPlaintext();
    return LocalDataIdentity.authenticated(legacyUserId);
  }

  @override
  Future<void> write(LocalDataIdentity identity) async {
    if (identity.isGuest) {
      await _withRetry(() => _storage.delete(key: _authenticatedUserIdKey));
      await _removeLegacyPlaintext();
      return;
    }
    await _withRetry(
      () =>
          _storage.write(key: _authenticatedUserIdKey, value: identity.userId!),
    );
    await _removeLegacyPlaintext();
  }
}

@immutable
final class LocalDataAccountErasureIntent {
  const LocalDataAccountErasureIntent({
    required this.identity,
    required this.capability,
  });

  final LocalDataIdentity identity;
  final String capability;

  @override
  bool operator ==(Object other) =>
      other is LocalDataAccountErasureIntent &&
      other.identity == identity &&
      other.capability == capability;

  @override
  int get hashCode => Object.hash(identity, capability);
}

/// Durable crash-recovery record for a user-confirmed account deletion.
///
/// The raw user id is held only by the platform credential store. Startup must
/// complete this identity's local erase before making Guest available.
abstract interface class LocalDataAccountErasureIntentPersistence {
  /// Use [mayBeAbandoned] when the caller can stop awaiting this read while
  /// its storage operation is still pending, for example at a deadline.
  Future<LocalDataAccountErasureIntent?> read({bool mayBeAbandoned = false});

  /// A live cutover supplies [requireCurrent] to fence selection and writes.
  /// A retry after a proven pre-write failure must also set [requireAbsent].
  Future<LocalDataAccountErasureIntent> create(
    LocalDataIdentity identity, {
    bool requireAbsent = false,
    void Function()? requireCurrent,
  });

  Future<void> clear(LocalDataAccountErasureIntent intent);
}

/// The initial read failed, timed out or was refused before an intent write
/// was invoked.
final class AccountErasureIntentPreWriteReadFailed
    with LoggableError
    implements Exception {
  const AccountErasureIntentPreWriteReadFailed();

  @override
  String get errorCode =>
      AppErrorCode.localAccountDeletionPersistenceUnavailable;
}

/// Startup could not read the stored intent from secure storage. Whether a
/// deletion is pending is unknown, so startup stays blocked until a reread.
final class AccountErasureIntentReadUnavailable
    with LoggableError
    implements Exception {
  const AccountErasureIntentReadUnavailable();

  @override
  String get errorCode =>
      AppErrorCode.localAccountDeletionPersistenceUnavailable;
}

/// A live read needs exclusive access until its native retry loop settles.
final class _AccountErasureIntentStorageBusy
    with LoggableError
    implements Exception {
  const _AccountErasureIntentStorageBusy();

  @override
  String get errorCode =>
      AppErrorCode.localAccountDeletionPersistenceUnavailable;
}

final class SecureStorageLocalDataAccountErasureIntentPersistence
    implements LocalDataAccountErasureIntentPersistence {
  SecureStorageLocalDataAccountErasureIntentPersistence({
    FlutterSecureStorage storage = SharedSecureStorage.standard,
    bool? retryTransientFailures,
    Duration Function(int attempt)? retryDelay,
  }) : _storage = storage,
       _retryTransientFailures = retryTransientFailures ?? Platform.isWindows,
       _retryDelay =
           retryDelay ??
           ((attempt) => Duration(milliseconds: 100 * (1 << attempt)));

  static const _key = 'unboundchat.pending_local_account_erasure_user_id_v1';
  static const _maxAttempts = 3;

  // The cutover's fixed credential slot is shared across persistence and
  // storage wrapper instances. Native reads can also change the store.
  static int _activeStorageOperations = 0;
  static bool _abandonableReadInFlight = false;

  // In this process a clear's match-and-delete never interleaves with a
  // create's read-and-write: a clear waits for every create in flight, and a
  // create refuses while a clear is pending. Creates may overlap one another,
  // since each verifies its own write. Clears may overlap one another: no
  // create is admitted while any clear is pending, and each clear waits for
  // the creates in flight when it started, so none reads before every write
  // has settled. That wait has no deadline: it lasts until each of those
  // creates settles, including its native write and the read that verifies
  // it. A live create bounds its reads; any other create's native reads are
  // unbounded too.
  static int _pendingClears = 0;
  static final _createsInFlight = <Future<void>>{};

  final FlutterSecureStorage _storage;
  final bool _retryTransientFailures;
  final Duration Function(int attempt) _retryDelay;

  Future<T> _withRetry<T>(
    Future<T> Function() operation, {
    void Function()? beforeAttempt,
    bool mayBeAbandoned = false,
  }) async {
    if (_abandonableReadInFlight ||
        (mayBeAbandoned && _activeStorageOperations != 0)) {
      throw const _AccountErasureIntentStorageBusy();
    }
    _activeStorageOperations++;
    if (mayBeAbandoned) _abandonableReadInFlight = true;
    try {
      if (!_retryTransientFailures) {
        beforeAttempt?.call();
        return await operation();
      }

      Object? lastError;
      StackTrace? lastStackTrace;
      for (var attempt = 0; attempt < _maxAttempts; attempt++) {
        beforeAttempt?.call();
        try {
          return await operation();
        } catch (error, stackTrace) {
          lastError = error;
          lastStackTrace = stackTrace;
          if (attempt < _maxAttempts - 1) {
            await Future<void>.delayed(_retryDelay(attempt));
          }
        }
      }
      Error.throwWithStackTrace(lastError!, lastStackTrace!);
    } finally {
      // This future outlives any caller deadline, including during backoff.
      _activeStorageOperations--;
      if (mayBeAbandoned) _abandonableReadInFlight = false;
    }
  }

  @override
  Future<LocalDataAccountErasureIntent?> read({
    bool mayBeAbandoned = false,
    bool forInitialLiveSelection = false,
    Duration? readBudget,
  }) async {
    final String? encoded;
    try {
      final read = _withRetry(
        () => _storage.read(key: _key),
        mayBeAbandoned: mayBeAbandoned || readBudget != null,
      );
      encoded = await (readBudget == null
          ? read
          : bounded(
              read,
              within: readBudget,
              onTimeout: LogEvents.storageSecureStorageReadTimedOut,
              reportError: (error, elapsed) {
                // Storage and the cutover already report ordinary read errors.
                if (error is TimeoutException) {
                  AppLogger.instance.event(
                    LogEvents.storageSecureStorageReadTimedOut,
                    fields: {
                      'operation': LogValue.token('read'),
                      'slotKind': LogValue.token('account_erasure_intent'),
                      'step': LogValue.token(
                        forInitialLiveSelection
                            ? 'intent_selection'
                            : 'intent_verification',
                      ),
                      'elapsedMs': LogValue.elapsed(elapsed),
                      'errorCode': LogValue.errorCode(
                        AppErrorCode.secureStorageReadTimedOut,
                      ),
                    },
                  );
                }
              },
            ));
      // log-hygiene: ignore SharedSecureStorage logs the native read; the cutover reports the typed refusal.
    } on Object catch (_, stackTrace) {
      if (!forInitialLiveSelection) rethrow;
      Error.throwWithStackTrace(
        const AccountErasureIntentPreWriteReadFailed(),
        stackTrace,
      );
    }
    if (encoded == null) return null;
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is! Map<String, dynamic> ||
          decoded['version'] != 1 ||
          decoded['user_id'] is! String ||
          (decoded['user_id'] as String).isEmpty ||
          decoded['capability'] is! String) {
        throw const FormatException('invalid account erasure intent');
      }
      final capability = decoded['capability'] as String;
      if (base64Decode(capability).length != 32) {
        throw const FormatException('invalid account erasure capability');
      }
      return LocalDataAccountErasureIntent(
        identity: LocalDataIdentity.authenticated(decoded['user_id'] as String),
        capability: capability,
      );
    } on Object {
      throw StateError('Local account erasure intent is invalid');
    }
  }

  /// Live selection supplies [requireCurrent] to fence each native write.
  /// A retry after a failed initial read also sets [requireAbsent].
  @override
  Future<LocalDataAccountErasureIntent> create(
    LocalDataIdentity identity, {
    bool requireAbsent = false,
    void Function()? requireCurrent,
  }) async {
    if (!identity.isAuthenticated) {
      throw ArgumentError('Account erasure intent requires authentication');
    }
    // Only the two reads have a caller deadline. The write retains native
    // ownership through actual settlement.
    final readBudget = requireCurrent == null
        ? null
        : InteractionBudgets.storage;
    // A pending clear holds the slot like a busy storage operation: a start
    // refuses it instead of waiting, or reusing an intent the clear deletes.
    if (_pendingClears != 0) {
      throw const AccountErasureIntentPreWriteReadFailed();
    }
    final settled = Completer<void>();
    _createsInFlight.add(settled.future);
    try {
      final existing = await read(
        forInitialLiveSelection: requireCurrent != null,
        readBudget: readBudget,
      );
      requireCurrent?.call();
      if (existing != null) {
        if (requireAbsent || existing.identity != identity) {
          throw StateError('Another account erasure intent is already pending');
        }
        return existing;
      }
      final random = Random.secure();
      final intent = LocalDataAccountErasureIntent(
        identity: identity,
        capability: base64Encode(
          List<int>.generate(32, (_) => random.nextInt(256), growable: false),
        ),
      );
      await _withRetry(
        () => _storage.write(
          key: _key,
          value: jsonEncode({
            'version': 1,
            'user_id': identity.userId,
            'capability': intent.capability,
          }),
        ),
        beforeAttempt: requireCurrent,
      );
      if (await read(readBudget: readBudget) != intent) {
        throw StateError('Failed to verify local account erasure intent');
      }
      return intent;
    } finally {
      _createsInFlight.remove(settled.future);
      settled.complete();
    }
  }

  @override
  Future<void> clear(LocalDataAccountErasureIntent intent) async {
    final createsInFlight = _createsInFlight.toList();
    _pendingClears++;
    try {
      if (createsInFlight.isNotEmpty) await Future.wait(createsInFlight);
      final persisted = await read();
      if (persisted != null && persisted != intent) {
        throw StateError('Refused to clear another account erasure intent');
      }
      await _withRetry(() => _storage.delete(key: _key));
      if (await read() != null) {
        throw StateError('Failed to clear local account erasure intent');
      }
    } finally {
      _pendingClears--;
    }
  }
}

final localDataAccountErasureIntentPersistenceProvider =
    Provider<LocalDataAccountErasureIntentPersistence>(
      (_) => SecureStorageLocalDataAccountErasureIntentPersistence(),
    );

final localDataIdentityPersistenceProvider =
    Provider<LocalDataIdentityPersistence>(
      (_) => SecureStorageLocalDataIdentityPersistence(),
    );

final localDataIdentityProvider =
    NotifierProvider<LocalDataIdentityNotifier, LocalDataIdentity>(
      LocalDataIdentityNotifier.new,
    );

class LocalDataIdentityNotifier extends Notifier<LocalDataIdentity> {
  @override
  LocalDataIdentity build() => const LocalDataIdentity.guest();

  /// Normal foreground startup: the restored Supabase session is
  /// authoritative, including an explicitly restored signed-out state.
  Future<LocalDataIdentity> initializeFromRestoredSession(
    String? userId,
  ) async {
    final identity = userId == null
        ? const LocalDataIdentity.guest()
        : LocalDataIdentity.authenticated(userId);
    await activate(identity);
    return identity;
  }

  /// Isolate/test startup fallback when no initialized Supabase client exists.
  Future<LocalDataIdentity> initializeFromPersistedIdentity() async {
    final identity = await ref
        .read(localDataIdentityPersistenceProvider)
        .read();
    state = identity;
    return identity;
  }

  /// Persists first, then publishes, so a failed persistence write cannot make
  /// the running provider disagree with the identity restored next startup.
  Future<void> activate(LocalDataIdentity identity) async {
    if (state == identity) {
      await ref.read(localDataIdentityPersistenceProvider).write(identity);
      return;
    }
    await ref.read(localDataIdentityPersistenceProvider).write(identity);
    state = identity;
  }

  /// Synchronous unit-test seam that never requires Supabase initialization.
  @visibleForTesting
  void setForTesting(LocalDataIdentity identity) {
    state = identity;
  }
}

enum LocalDataPartitionAccess { ready, switching, error }

final localDataPartitionAccessProvider =
    NotifierProvider<
      LocalDataPartitionAccessNotifier,
      LocalDataPartitionAccess
    >(LocalDataPartitionAccessNotifier.new);

class LocalDataPartitionAccessNotifier
    extends Notifier<LocalDataPartitionAccess> {
  @override
  LocalDataPartitionAccess build() => LocalDataPartitionAccess.ready;

  void setAccess(LocalDataPartitionAccess value) => state = value;
}

const _localDataSyncConfirmationKeyPrefix =
    'legacy_guest_workspace_sync_confirmation_v1.';

String localDataSyncConfirmationPreferenceKey(LocalDataIdentity identity) {
  if (!identity.isAuthenticated) {
    throw ArgumentError('A sync-confirmation gate requires authentication');
  }
  return '$_localDataSyncConfirmationKeyPrefix${identity.namespace}';
}

abstract interface class LocalDataSyncConfirmationPersistence {
  Future<bool> isRequired(LocalDataIdentity identity);

  Future<void> setRequired(LocalDataIdentity identity);

  Future<void> clear(LocalDataIdentity identity);
}

final class SharedPreferencesLocalDataSyncConfirmationPersistence
    implements LocalDataSyncConfirmationPersistence {
  @override
  Future<bool> isRequired(LocalDataIdentity identity) async {
    if (identity.isGuest) return false;
    final preferences = await SharedPreferences.getInstance();
    return preferences.requiresUploadConfirmation(identity);
  }

  @override
  Future<void> setRequired(LocalDataIdentity identity) async {
    final preferences = await SharedPreferences.getInstance();
    final saved = await preferences.setBool(
      localDataSyncConfirmationPreferenceKey(identity),
      true,
    );
    if (!saved) {
      throw StateError('Failed to persist local sync-confirmation gate');
    }
  }

  @override
  Future<void> clear(LocalDataIdentity identity) async {
    if (identity.isGuest) return;
    final preferences = await SharedPreferences.getInstance();
    await preferences.clearUploadConfirmation(identity);
  }
}

final localDataSyncConfirmationPersistenceProvider =
    Provider<LocalDataSyncConfirmationPersistence>(
      (_) => SharedPreferencesLocalDataSyncConfirmationPersistence(),
    );

@immutable
final class LocalDataSyncConfirmationState {
  const LocalDataSyncConfirmationState({
    required this.identity,
    required this.isRequired,
  });

  final LocalDataIdentity identity;
  final bool isRequired;
}

final localDataSyncConfirmationProvider =
    NotifierProvider<
      LocalDataSyncConfirmationNotifier,
      LocalDataSyncConfirmationState
    >(LocalDataSyncConfirmationNotifier.new);

/// Persisted fail-closed gate for imported Guest rows. It is activated before
/// account-bound providers are rebuilt, so sync can never observe a target
/// partition without also observing its confirmation requirement.
class LocalDataSyncConfirmationNotifier
    extends Notifier<LocalDataSyncConfirmationState> {
  int _activationGeneration = 0;

  @override
  LocalDataSyncConfirmationState build() {
    final identity = ref.watch(localDataIdentityProvider);
    _activationGeneration++;
    // Authentication alone never proves that this account granted upload consent.
    return LocalDataSyncConfirmationState(
      identity: identity,
      isRequired: identity.isAuthenticated,
    );
  }

  Future<void> activate(LocalDataIdentity identity) async {
    if (ref.read(localDataIdentityProvider) != identity) {
      throw StateError('Local sync-confirmation identity is not active');
    }
    final generation = ++_activationGeneration;
    state = LocalDataSyncConfirmationState(
      identity: identity,
      isRequired: identity.isAuthenticated,
    );
    final required = await ref
        .read(localDataSyncConfirmationPersistenceProvider)
        .isRequired(identity);
    if (!_isCurrentActivation(identity, generation)) return;
    state = LocalDataSyncConfirmationState(
      identity: identity,
      isRequired: required,
    );
  }

  Future<void> requireConfirmation(LocalDataIdentity identity) async {
    _requireActiveIdentity(identity);
    final generation = _activationGeneration;
    await ref
        .read(localDataSyncConfirmationPersistenceProvider)
        .setRequired(identity);
    if (!_isCurrentActivation(identity, generation)) return;
    state = LocalDataSyncConfirmationState(
      identity: identity,
      isRequired: true,
    );
  }

  Future<void> confirm(LocalDataIdentity identity) async {
    _requireActiveIdentity(identity);
    final generation = _activationGeneration;
    await ref
        .read(localDataSyncConfirmationPersistenceProvider)
        .clear(identity);
    if (!_isCurrentActivation(identity, generation)) return;
    state = LocalDataSyncConfirmationState(
      identity: identity,
      isRequired: false,
    );
  }

  bool isRequiredFor(LocalDataIdentity identity) {
    return state.identity != identity || state.isRequired;
  }

  // Persistence retains its captured account key, but late completion cannot
  // publish into another activation, including an A → B → A transition.
  bool _isCurrentActivation(LocalDataIdentity identity, int generation) =>
      ref.mounted &&
      _activationGeneration == generation &&
      ref.read(localDataIdentityProvider) == identity &&
      state.identity == identity;

  void _requireActiveIdentity(LocalDataIdentity identity) {
    if (!identity.isAuthenticated ||
        ref.read(localDataIdentityProvider) != identity ||
        state.identity != identity) {
      throw StateError('Local sync-confirmation identity is not active');
    }
  }
}
