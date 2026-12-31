// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;

import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/storage/shared_secure_storage.dart';
import '../../core/config/agent_test_config.dart';
import '../../core/config/supabase_public_key.dart';
import '../debug_control/network_simulator.dart';
import 'desktop_preferences.dart';
part 'secure_auth_callback_intent.dart';
part 'secure_auth_bootstrap.dart';

/// Minimal encrypted key-value contract used by Supabase auth persistence.
abstract interface class SupabaseAuthSecretStore {
  /// Injected stores read without changing persisted data.
  Future<String?> read(String key);

  Future<void> write(String key, String value);

  Future<void> delete(String key);
}

class _FlutterSupabaseAuthSecretStore implements SupabaseAuthSecretStore {
  const _FlutterSupabaseAuthSecretStore();

  static const _storage = SharedSecureStorage.standard;
  static const _maxAttempts = 3;
  static const _baseDelay = Duration(milliseconds: 100);

  // Windows compatibility reads migrate and delete legacy entries. Android
  // may migrate during native initialization, even on a read. Linux and the
  // default Apple configuration only look up stored data.
  static bool get _readMayMutate =>
      !(Platform.isLinux || Platform.isIOS || Platform.isMacOS);

  Future<T> _retry<T>(Future<T> Function() operation) async {
    if (!Platform.isWindows) return operation();

    Object? lastError;
    StackTrace? lastStackTrace;
    for (var attempt = 0; attempt < _maxAttempts; attempt++) {
      try {
        return await operation();
      } catch (error, stackTrace) {
        lastError = error;
        lastStackTrace = stackTrace;
        if (attempt < _maxAttempts - 1) {
          await Future<void>.delayed(_baseDelay * (1 << attempt));
        }
      }
    }
    Error.throwWithStackTrace(lastError!, lastStackTrace!);
  }

  @override
  Future<String?> read(String key) => _retry(() => _storage.read(key: key));

  @override
  Future<void> write(String key, String value) =>
      _retry(() => _storage.write(key: key, value: value));

  @override
  Future<void> delete(String key) => _retry(() => _storage.delete(key: key));
}

/// Encrypted persistence for both Supabase sessions and PKCE verifiers.
///
/// The default Supabase Flutter storage uses SharedPreferences. Initialization
/// migrates that legacy session exactly once, deleting the plaintext only after
/// the encrypted write succeeds. PKCE values are migrated lazily because GoTrue
/// supplies their storage keys only when an OAuth flow resumes.
class SecureSupabaseAuthStorage extends LocalStorage
    implements GotrueAsyncStorage {
  SecureSupabaseAuthStorage({
    required this.legacySessionKey,
    SupabaseAuthSecretStore? secretStore,
    Future<SharedPreferences> Function()? legacyPreferences,
    DateTime Function()? clock,
  }) : _secretStore = secretStore ?? const _FlutterSupabaseAuthSecretStore(),
       _legacyPreferences = legacyPreferences ?? SharedPreferences.getInstance,
       _clock = clock ?? DateTime.now;

  static const sessionStorageKey = 'unboundchat.supabase.auth.session.v1';
  static const _pkceStoragePrefix = 'unboundchat.supabase.auth.pkce.v1.';

  final String legacySessionKey;
  final DateTime Function() _clock;

  /// One clock shared by journal expiry, dispatch admission and recovery UI.
  DateTime authCallbackNow() => _clock();
  final SupabaseAuthSecretStore _secretStore;
  final Future<SharedPreferences> Function() _legacyPreferences;

  Future<void>? _initialization;
  Future<void> _sessionWrites = Future<void>.value();
  bool _sessionPersistenceFailed = false;
  int _recoverySaveHandoffs = 0;
  late SharedPreferences _preferences;

  @override
  Future<void> initialize() => _initialization ??= _initializeRetryable();

  Future<void> _initializeRetryable() async {
    try {
      await _initialize();
    } on Object {
      // SharedSecureStorage reports native read failures; the startup boundary
      // reports the failed initialization. Keep its original error retryable.
      _initialization = null;
      rethrow;
    }
  }

  Future<void> _initialize() async {
    _preferences = await _legacyPreferences();
    final journal = await _retrySaveBoot(
      () => _secretStore.read(SecureAuthCallbackIntentStorage.intentStorageKey),
    );
    if (journal == null
        ? await _retrySaveBoot(_hasSaveEscape)
        : !_declaresVersionTwo(journal)) {
      await _reconcileRecoverySave(journal);
      return;
    }
    await _migrateLegacyValue(
      legacyKey: legacySessionKey,
      secureKey: sessionStorageKey,
    );
    await _reconcileInterruptedAuthCallback();
    if (journal == null) await _discardOrphanedSavePending();
  }

  bool _declaresVersionTwo(String raw) {
    try {
      final value = jsonDecode(raw);
      return value is Map<String, dynamic> && value['version'] == 2;
      // log-hygiene: ignore unidentifiable evidence is reported by recovery Save reconciliation
    } on FormatException {
      return false;
    }
  }

  Future<T> _retrySaveBoot<T>(Future<T> Function() action) async {
    Object? firstError;
    StackTrace? firstStack;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        return await action();
      } on Object catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
      }
    }
    Error.throwWithStackTrace(firstError!, firstStack!);
  }

  Future<void> _ensureInitialized() => initialize();

  Future<void> _migrateLegacyValue({
    required String legacyKey,
    required String secureKey,
  }) async {
    final encryptedValue = await _secretStore.read(secureKey);
    if (encryptedValue != null) {
      await _removeLegacyValue(legacyKey);
      return;
    }

    final legacyValue = _preferences.getString(legacyKey);
    if (legacyValue == null) return;

    await _secretStore.write(secureKey, legacyValue);
    await _removeLegacyValue(legacyKey);
  }

  Future<void> _removeLegacyValue(String key) async {
    if (_preferences.containsKey(key)) {
      final removed = await _preferences.remove(key);
      if (!removed || _preferences.containsKey(key)) {
        throw StateError('Failed to remove plaintext auth storage');
      }
    }
    if (key == legacySessionKey) await DesktopPreferences.eraseUnreadable();
  }

  Future<void> _purgeLegacyValue(String key) async {
    // SharedPreferences evicts its cached entry before platform removal settles.
    await _preferences.reload();
    if (!_preferences.containsKey(key)) return;
    final removed = await _preferences.remove(key);
    await _preferences.reload();
    if (!removed || _preferences.containsKey(key)) {
      throw StateError('Failed to purge plaintext auth storage');
    }
  }

  Future<void> _clearCanonicalSession() async {
    await _purgeLegacyValue(legacySessionKey);
    await _secretStore.delete(sessionStorageKey);
  }

  String _pkceStorageKey(String key) {
    final encoded = base64Url.encode(utf8.encode(key)).replaceAll('=', '');
    return '$_pkceStoragePrefix$encoded';
  }

  @override
  Future<bool> hasAccessToken() async {
    await _ensureInitialized();
    return await _secretStore.read(sessionStorageKey) != null;
  }

  @override
  Future<String?> accessToken() async {
    await _ensureInitialized();
    return _secretStore.read(sessionStorageKey);
  }

  Future<T> _enqueueSession<T>(Future<T> Function() action) async {
    final previous = _sessionWrites;
    final settled = Completer<void>();
    // Reserve this position before suspending so callers retain FIFO order.
    _sessionWrites = settled.future;
    try {
      await previous;
      return await action();
    } finally {
      // The next operation waits for settlement. The caller receives the
      // result or original error from this operation.
      settled.complete();
    }
  }

  Future<T> _trackSessionPersistence<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on Object catch (error) {
      _sessionPersistenceFailed = true;
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.storageAuthPersistenceTimedOut
            : LogEvents.storageAuthPersistenceDegraded,
        fields: asyncFailureFields(
          error,
          source: 'secure_supabase_auth_storage',
          operation: 'write_session',
          category: 'storage',
        ),
      );
      rethrow;
    }
  }

  Future<void> _writeSession(Future<bool> Function() action) => _enqueueSession(
    () => _trackSessionPersistence(() async {
      // Quarantined candidates and cleanup do not prove canonical persistence.
      // Only a successful actual canonical write can settle earlier write debt.
      if (await action()) _sessionPersistenceFailed = false;
    }),
  );

  Future<void> _settleCallback(
    Future<_CallbackSettlement> Function() action,
  ) async {
    final outcome = await _enqueueSession(
      () => _trackSessionPersistence(() async {
        final result = await action();
        if (result == _CallbackSettlement.canonical) {
          _sessionPersistenceFailed = false;
        }
        return result;
      }),
    );
    // Supersession is an expected settlement result. The caller reports it
    // through the existing refusal path, and any earlier write debt remains.
    if (outcome == _CallbackSettlement.superseded) {
      throw const AuthCallbackStorageUnavailable();
    }
  }

  static Session? _parseSdkSession(String raw) {
    if (utf8.encode(raw).length > 64 * 1024) return null;
    try {
      final json = jsonDecode(raw);
      if (json is! Map<String, dynamic>) return null;
      final session = Session.fromJson(json);
      if (session == null ||
          session.accessToken.trim().isEmpty ||
          session.tokenType.trim().isEmpty ||
          session.user.id.trim().isEmpty) {
        return null;
      }
      return session;
      // log-hygiene: ignore rejected SDK shapes retain raw quarantine without replay authority
    } on Object {
      return null;
    }
  }

  static bool _isSaveReplacement(Session session, AuthCallbackIntent intent) {
    if (session.user.id != intent.recoveryUserId) return true;
    final admitted = _parseSdkSession(intent.previousSession!);
    return session.refreshToken != admitted?.refreshToken;
  }

  @override
  Future<void> persistSession(String persistSessionString) {
    // Reserve the SDK event's ordering before initialization can suspend it.
    return _writeSession(() async {
      await _ensureInitialized();
      if (utf8.encode(persistSessionString).length > 64 * 1024) {
        throw const AuthCallbackStorageUnavailable();
      }
      final intent = await _readCallbackIntent();
      if (intent != null && intent._isSave) {
        final session = _parseSdkSession(persistSessionString);
        if (session != null &&
            _isSaveReplacement(session, intent) &&
            await _writeSavePending(
              intent,
              _PendingSave(persistSessionString),
              requiresPriorEvent: session.user.id == intent.recoveryUserId,
            )) {
          return false;
        }
      }
      if (intent?.phase == AuthCallbackPhase.claimed ||
          intent?.phase == AuthCallbackPhase.committed) {
        await _secretStore.write(
          SecureAuthCallbackIntentStorage.candidateStorageKey,
          persistSessionString,
        );
        return false;
      }
      if (intent?.phase == AuthCallbackPhase.recoveryReady &&
          persistSessionString != await _secretStore.read(sessionStorageKey)) {
        await _retireRecoveryBeforeSessionChange(intent!);
      }
      await _secretStore.write(sessionStorageKey, persistSessionString);
      await _removeLegacyValue(legacySessionKey);
      return true;
    });
  }

  @override
  Future<void> removePersistedSession() {
    final handoffsAtAdmission = _recoverySaveHandoffs;
    // A callback read must not overtake this already-admitted SDK event.
    return _writeSession(() async {
      await _ensureInitialized();
      final intent = await _readCallbackIntent();
      if (intent != null && intent._isSave) {
        await _writeSavePending(intent, const _PendingSave(null));
        return false;
      }
      if (intent?.phase == AuthCallbackPhase.claimed ||
          intent?.phase == AuthCallbackPhase.committed) {
        await _secretStore.write(
          SecureAuthCallbackIntentStorage.candidateStorageKey,
          'null',
        );
        return false;
      }
      if (intent?.phase == AuthCallbackPhase.recoveryReady) {
        await _retireRecoveryBeforeSessionChange(intent!);
      }
      if (_recoverySaveHandoffs != handoffsAtAdmission) {
        await _clearCanonicalSession();
      } else {
        await _removeFromBothStores(
          legacyKey: legacySessionKey,
          secureKey: sessionStorageKey,
        );
      }
      return true;
    });
  }

  /// Joins every admitted session write, then proves no durable session
  /// remains. The SDK reports a failed removal without propagating it, and a
  /// removal admitted under a callback or Save intent settles as a quarantined
  /// candidate; neither removes the canonical session.
  ///
  /// Throws when the encrypted or plaintext session is still present, when the
  /// last canonical write or removal failed, or when the proof read fails.
  Future<void> confirmPersistedSessionRemoved() => _enqueueSession(() async {
    await _ensureInitialized();
    // SharedPreferences serves its cache until the platform copy is reloaded.
    await _preferences.reload();
    if (_sessionPersistenceFailed ||
        _preferences.containsKey(legacySessionKey) ||
        await _secretStore.read(sessionStorageKey) != null) {
      throw StateError('Persisted auth session removal is unconfirmed');
    }
  });

  @override
  Future<String?> getItem({required String key}) async {
    await _ensureInitialized();
    final secureKey = _pkceStorageKey(key);
    await _migrateLegacyValue(legacyKey: key, secureKey: secureKey);
    return _secretStore.read(secureKey);
  }

  @override
  Future<void> setItem({required String key, required String value}) async {
    await _ensureInitialized();
    await _secretStore.write(_pkceStorageKey(key), value);
    await _removeLegacyValue(key);
  }

  @override
  Future<void> removeItem({required String key}) async {
    await _ensureInitialized();
    await _removeFromBothStores(
      legacyKey: key,
      secureKey: _pkceStorageKey(key),
    );
  }

  Future<void> _removeFromBothStores({
    required String legacyKey,
    required String secureKey,
  }) async {
    Object? firstError;
    StackTrace? firstStackTrace;
    try {
      await _removeLegacyValue(legacyKey);
    } catch (error, stackTrace) {
      firstError = error;
      firstStackTrace = stackTrace;
    }
    try {
      await _secretStore.delete(secureKey);
    } catch (error, stackTrace) {
      firstError ??= error;
      firstStackTrace ??= stackTrace;
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
  }
}

FlutterAuthClientOptions secureSupabaseAuthOptions({
  required String supabaseUrl,
  SecureSupabaseAuthStorage? storage,
  bool detectSessionInUri = true,
}) {
  final resolvedStorage =
      storage ??
      SecureSupabaseAuthStorage(
        legacySessionKey:
            'sb-${Uri.parse(supabaseUrl).host.split('.').first}-auth-token',
      );
  return FlutterAuthClientOptions(
    authFlowType: AuthFlowType.pkce,
    localStorage: resolvedStorage,
    pkceAsyncStorage: resolvedStorage,
    detectSessionInUri: detectSessionInUri,
  );
}
