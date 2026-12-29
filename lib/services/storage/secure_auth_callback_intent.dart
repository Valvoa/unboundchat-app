// SPDX-License-Identifier: MIT
part of 'secure_supabase_auth_storage.dart';

const _pendingSaveStorageKey =
    '${SecureAuthCallbackIntentStorage.candidateStorageKey}.save-pending.v1';
const _saveEscapeStorageKey =
    '${SecureAuthCallbackIntentStorage.intentStorageKey}.save-escape.v1';

String _authDigest(String raw) => sha256.convert(utf8.encode(raw)).toString();

bool _validAuthDigest(Object? digest) =>
    digest is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(digest);

enum _CallbackSettlement { retired, canonical, superseded }

enum _SaveBootOutcome { retired, rolledForward, escaped }

/// Originating request, established before any provider callback is admitted.
enum AuthCallbackKind { google, passwordRecovery }

/// Durable effect boundary. A claimed exchange has not yet proved app identity.
enum AuthCallbackPhase { preparing, ready, claimed, committed, recoveryReady }

/// Device-only encrypted journal. Never export, log, or put this in a route.
final class AuthCallbackIntent {
  AuthCallbackIntent._({
    required this.instance,
    required this.kind,
    required this.phase,
    required this.expiresAt,
    required this.previousSession,
    required this.expectedUserId,
    required this.verifierDigest,
    this.recoveryUserId,
    this.provedSessionDigest,
    int version = 2,
    String? plannedSessionDigest,
  }) : _version = version,
       _plannedSessionDigest = plannedSessionDigest;

  final String instance;
  final AuthCallbackKind kind;
  final AuthCallbackPhase phase;
  final DateTime expiresAt;
  final String? previousSession;
  final String? expectedUserId;
  final String? verifierDigest;
  final String? recoveryUserId;
  final String? provedSessionDigest;
  final int _version;
  final String? _plannedSessionDigest;
  bool get _isSave => _version == 3;

  AuthCallbackIntent _advance(
    AuthCallbackPhase next, {
    String? digest,
    String? recoveryUser,
    String? provedSession,
    String? originatingSession,
    int? version,
    String? plannedSession,
  }) => AuthCallbackIntent._(
    instance: instance,
    kind: kind,
    phase: next,
    expiresAt: expiresAt,
    previousSession: originatingSession ?? previousSession,
    expectedUserId: expectedUserId,
    verifierDigest: digest ?? verifierDigest,
    recoveryUserId: recoveryUser ?? recoveryUserId,
    provedSessionDigest: provedSession ?? provedSessionDigest,
    version: version ?? _version,
    plannedSessionDigest: plannedSession ?? _plannedSessionDigest,
  );

  Map<String, Object?> _encode() => {
    'version': _version,
    'instance': instance,
    'kind': kind.name,
    'phase': phase.name,
    'expiresAt': expiresAt.millisecondsSinceEpoch,
    'previousSession': previousSession,
    'expectedUserId': expectedUserId,
    'verifierDigest': verifierDigest,
    'recoveryUserId': recoveryUserId,
    'provedSessionDigest': provedSessionDigest,
    if (_isSave) 'plannedSessionDigest': _plannedSessionDigest,
  };

  static AuthCallbackIntent _decode(String raw) {
    if (utf8.encode(raw).length > 96 * 1024) {
      throw const AuthCallbackStorageUnavailable();
    }
    final value = jsonDecode(raw);
    final save =
        value is Map<String, dynamic> &&
        value['version'] is int &&
        value['version'] == 3;
    if (value is! Map<String, dynamic> ||
        value.length != (save ? 11 : 10) ||
        (value['version'] != 2 && !save) ||
        value['instance'] is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(value['instance'] as String) ||
        value['expiresAt'] is! int ||
        (value['previousSession'] != null &&
            value['previousSession'] is! String) ||
        (value['expectedUserId'] != null &&
            value['expectedUserId'] is! String) ||
        (value['recoveryUserId'] != null &&
            value['recoveryUserId'] is! String) ||
        (value['provedSessionDigest'] != null &&
            !_validAuthDigest(value['provedSessionDigest'])) ||
        (value['verifierDigest'] != null &&
            !_validAuthDigest(value['verifierDigest'])) ||
        (save &&
            value['plannedSessionDigest'] != null &&
            !_validAuthDigest(value['plannedSessionDigest']))) {
      throw const AuthCallbackStorageUnavailable();
    }
    final previous = value['previousSession'] as String?;
    if (previous != null && utf8.encode(previous).length > 64 * 1024) {
      throw const AuthCallbackStorageUnavailable();
    }
    final milliseconds = value['expiresAt'] as int;
    if (save &&
        (milliseconds < -8640000000000000 || milliseconds > 8640000000000000)) {
      throw const AuthCallbackStorageUnavailable();
    }
    final kind = AuthCallbackKind.values.where((v) => v.name == value['kind']);
    final phase = AuthCallbackPhase.values.where(
      (v) => v.name == value['phase'],
    );
    if (kind.length != 1 || phase.length != 1) {
      throw const AuthCallbackStorageUnavailable();
    }
    final result = AuthCallbackIntent._(
      instance: value['instance'] as String,
      kind: kind.single,
      phase: phase.single,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(milliseconds),
      previousSession: value['previousSession'] as String?,
      expectedUserId: value['expectedUserId'] as String?,
      verifierDigest: value['verifierDigest'] as String?,
      recoveryUserId: value['recoveryUserId'] as String?,
      provedSessionDigest: value['provedSessionDigest'] as String?,
      version: save ? 3 : 2,
      plannedSessionDigest: save
          ? value['plannedSessionDigest'] as String?
          : null,
    );
    if (result.phase != AuthCallbackPhase.preparing &&
            result.verifierDigest == null ||
        (result.phase == AuthCallbackPhase.committed ||
                result.phase == AuthCallbackPhase.recoveryReady) &&
            result.provedSessionDigest == null ||
        result.phase == AuthCallbackPhase.recoveryReady &&
            (result.kind != AuthCallbackKind.passwordRecovery ||
                result.recoveryUserId == null)) {
      throw const AuthCallbackStorageUnavailable();
    }
    if (save) {
      final validated = result._encode();
      if (!validated.keys.every(value.containsKey) ||
          !result._hasValidSaveProof ||
          jsonEncode({for (final key in value.keys) key: validated[key]}) !=
              raw) {
        throw const AuthCallbackStorageUnavailable();
      }
    }
    return result;
  }

  bool get _hasValidSaveProof {
    final previous = previousSession;
    if (kind != AuthCallbackKind.passwordRecovery ||
        recoveryUserId?.trim().isNotEmpty != true ||
        previous == null ||
        verifierDigest == null ||
        provedSessionDigest == null) {
      return false;
    }
    return switch (phase) {
      AuthCallbackPhase.claimed => provedSessionDigest == _authDigest(previous),
      AuthCallbackPhase.committed =>
        _plannedSessionDigest == provedSessionDigest,
      _ => false,
    };
  }
}

/// Content-free storage refusal; uncertainty cannot become callback authority.
final class AuthCallbackStorageUnavailable implements Exception {
  const AuthCallbackStorageUnavailable();
}

final class _PendingSave {
  const _PendingSave(this.session);

  final String? session;

  String encode(AuthCallbackIntent intent) {
    final body = {
      'version': 1,
      'saveInstance': intent.instance,
      'disposition': session == null ? 'clear' : 'replace',
      'session': session,
    };
    return jsonEncode({...body, 'digest': _authDigest(jsonEncode(body))});
  }

  static _PendingSave decode(String raw, AuthCallbackIntent intent) {
    if (utf8.encode(raw).length > 192 * 1024) {
      throw const AuthCallbackStorageUnavailable();
    }
    final Object? json;
    try {
      json = jsonDecode(raw);
    } on FormatException {
      throw const AuthCallbackStorageUnavailable();
    }
    if (json is! Map<String, dynamic>) {
      throw const AuthCallbackStorageUnavailable();
    }
    final session = json['session'];
    if (session != null) {
      final parsed = session is String
          ? SecureSupabaseAuthStorage._parseSdkSession(session)
          : null;
      if (parsed == null ||
          !SecureSupabaseAuthStorage._isSaveReplacement(parsed, intent)) {
        throw const AuthCallbackStorageUnavailable();
      }
    }
    final pending = _PendingSave(session as String?);
    if (pending.encode(intent) != raw) {
      throw const AuthCallbackStorageUnavailable();
    }
    return pending;
  }
}

extension SecureAuthCallbackIntentStorage on SecureSupabaseAuthStorage {
  static const intentStorageKey = 'unboundchat.supabase.auth.callback.v1';
  static const verifierStorageKey = 'supabase.auth.token-code-verifier';
  static const candidateStorageKey = 'unboundchat.supabase.auth.candidate.v1';

  // Enqueue immediately, including during bootstrap: a read cannot publish
  // recovery authority ahead of an already admitted SDK session mutation.
  Future<AuthCallbackIntent?> readCallbackIntent() => _enqueueSession(() async {
    // Initialization can migrate or reconcile persisted state.
    await _trackSessionPersistence(initialize);
    if (_sessionPersistenceFailed) {
      throw const AuthCallbackStorageUnavailable();
    }
    if (_secretStore is _FlutterSupabaseAuthSecretStore &&
        _FlutterSupabaseAuthSecretStore._readMayMutate) {
      return _trackSessionPersistence(_readCallbackIntent);
    }
    // SharedSecureStorage reports native lookup failures. The auth operation
    // reports its own failure, including journal decoding errors.
    return _readCallbackIntent();
  });

  /// Auth events retire only an already proved form, in actual session order.
  /// A legitimate exchange emits signed-in while its claim is still held; that
  /// event cannot erase the claim or a later, newly proved recovery workflow.
  ///
  /// Cleanup never settles earlier debt. As in [readCallbackIntent], a failed
  /// journal read that cannot mutate storage leaves no debt: the journal stays
  /// unretired and every later reader checks it again.
  Future<String?> retireRecoveryReadyAfterAuthEvent() =>
      _enqueueSession(() async {
        await _trackSessionPersistence(initialize);
        final current =
            _secretStore is _FlutterSupabaseAuthSecretStore &&
                _FlutterSupabaseAuthSecretStore._readMayMutate
            ? await _trackSessionPersistence(_readCallbackIntent)
            : await _readCallbackIntent();
        if (current?.phase != AuthCallbackPhase.recoveryReady) return null;
        await _trackSessionPersistence(
          () => _retireRecoveryBeforeSessionChange(current!),
        );
        return current!.instance;
      });

  Future<AuthCallbackIntent?> _readCallbackIntent() async {
    final raw = await _secretStore.read(intentStorageKey);
    if (raw == null) return null;
    return AuthCallbackIntent._decode(raw);
  }

  Future<_PendingSave?> _readSavePending(AuthCallbackIntent intent) async {
    final raw = await _secretStore.read(_pendingSaveStorageKey);
    return raw == null ? null : _PendingSave.decode(raw, intent);
  }

  Future<bool> _writeSavePending(
    AuthCallbackIntent intent,
    _PendingSave pending, {
    bool requiresPriorEvent = false,
  }) async {
    // Validate the active authority before atomically overwriting its slot.
    final previous = await _readSavePending(intent);
    if (requiresPriorEvent && previous == null) return false;
    await _secretStore.write(_pendingSaveStorageKey, pending.encode(intent));
    return true;
  }

  Future<void> _writeCallbackIntent(AuthCallbackIntent intent) async {
    final encoded = jsonEncode(intent._encode());
    // JSON escaping can exceed the raw session size by several times.
    if (utf8.encode(encoded).length > 96 * 1024) {
      throw const AuthCallbackStorageUnavailable();
    }
    await _secretStore.write(intentStorageKey, encoded);
  }

  /// The caller holds app-wide account serialization before invoking this.
  Future<AuthCallbackIntent> prepareCallbackIntent(
    AuthCallbackKind kind, {
    required String? expectedUserId,
    required DateTime expiresAt,
  }) async {
    await initialize();
    await _sessionWrites;
    if (_sessionPersistenceFailed) throw const AuthCallbackStorageUnavailable();
    if (await _readCallbackIntent() != null) {
      throw const AuthCallbackStorageUnavailable();
    }
    final prior = await _secretStore.read(
      SecureSupabaseAuthStorage.sessionStorageKey,
    );
    if (prior != null && utf8.encode(prior).length > 64 * 1024) {
      throw const AuthCallbackStorageUnavailable();
    }
    final random = Random.secure();
    final instance = base64Url
        .encode(List<int>.generate(32, (_) => random.nextInt(256)))
        .replaceAll('=', '');
    final intent = AuthCallbackIntent._(
      instance: instance,
      kind: kind,
      phase: AuthCallbackPhase.preparing,
      expiresAt: expiresAt,
      previousSession: prior,
      expectedUserId: expectedUserId,
      verifierDigest: null,
    );
    // Persist the preparing marker before replacing the SDK's one shared
    // verifier. A crash or uncertain email request cannot inherit an old key.
    await _writeCallbackIntent(intent);
    await removeItem(key: verifierStorageKey);
    return intent;
  }

  Future<AuthCallbackIntent> armCallbackIntent(
    AuthCallbackIntent intent,
  ) async {
    await _requireIntent(intent, AuthCallbackPhase.preparing);
    final verifier = await getItem(key: verifierStorageKey);
    if (verifier == null || verifier.isEmpty || verifier.length > 1024) {
      throw const AuthCallbackStorageUnavailable();
    }
    final isRecovery = verifier.endsWith('/passwordRecovery');
    if (isRecovery != (intent.kind == AuthCallbackKind.passwordRecovery)) {
      throw const AuthCallbackStorageUnavailable();
    }
    final ready = intent._advance(
      AuthCallbackPhase.ready,
      digest: sha256.convert(utf8.encode(verifier)).toString(),
    );
    await _writeCallbackIntent(ready);
    return ready;
  }

  Future<AuthCallbackIntent> claimCallbackIntent(
    AuthCallbackIntent intent,
  ) async {
    await _sessionWrites;
    if (_sessionPersistenceFailed) throw const AuthCallbackStorageUnavailable();
    await _requireIntent(intent, AuthCallbackPhase.ready);
    if (await _secretStore.read(SecureSupabaseAuthStorage.sessionStorageKey) !=
        intent.previousSession) {
      // A refresh or another sign-in cannot inherit an older rollback snapshot.
      throw const AuthCallbackStorageUnavailable();
    }
    final verifier = await getItem(key: verifierStorageKey);
    if (verifier == null ||
        sha256.convert(utf8.encode(verifier)).toString() !=
            intent.verifierDigest) {
      throw const AuthCallbackStorageUnavailable();
    }
    final claimed = intent._advance(AuthCallbackPhase.claimed);
    // This write must finish before token dispatch. It is startup quarantine
    // if the SDK later saves its candidate before app profile/partition proof.
    await _writeCallbackIntent(claimed);
    await _sessionWrites;
    if (_sessionPersistenceFailed ||
        await _secretStore.read(SecureSupabaseAuthStorage.sessionStorageKey) !=
            intent.previousSession) {
      // The claimed journal remains quarantine if persistence changed while
      // the claim write was held. This is not permission to exchange a code.
      throw const AuthCallbackStorageUnavailable();
    }
    return claimed;
  }

  /// Returns a definitely rejected recovery claim to ready so a retyped code
  /// can claim it again. Expiry, rollback snapshot and verifier digest stay, so
  /// the request window does not restart. The single journal write is the
  /// commit point: until it lands the claimed journal stays startup quarantine.
  /// Any SDK candidate written under the claim is an effect, not a refusal.
  Future<AuthCallbackIntent> releaseRejectedRecoveryClaim(
    AuthCallbackIntent claimed, {
    required bool Function() isCurrent,
  }) async {
    // Join SDK events emitted from microtasks before reserving this position.
    await Future<void>(() {});
    return _enqueueSession(() async {
      await initialize();
      final current = await _readCallbackIntent();
      if (_sessionPersistenceFailed ||
          current == null ||
          current._isSave ||
          current.kind != AuthCallbackKind.passwordRecovery ||
          current.instance != claimed.instance ||
          current.phase != AuthCallbackPhase.claimed ||
          current._version != claimed._version ||
          current.previousSession != claimed.previousSession ||
          !_clock().isBefore(current.expiresAt) ||
          await _secretStore.read(
                SecureSupabaseAuthStorage.sessionStorageKey,
              ) !=
              current.previousSession ||
          await _secretStore.read(candidateStorageKey) != null) {
        throw const AuthCallbackStorageUnavailable();
      }
      // The next claim re-checks this digest. A missing or foreign verifier
      // cannot claim again, so it must not be released into a ready request.
      final verifier = await getItem(key: verifierStorageKey);
      if (verifier == null || _authDigest(verifier) != current.verifierDigest) {
        throw const AuthCallbackStorageUnavailable();
      }
      if (!isCurrent()) throw const AuthCallbackStorageUnavailable();
      final ready = current._advance(AuthCallbackPhase.ready);
      await _writeCallbackIntent(ready);
      if (!isCurrent()) {
        // The operation ended during the write: put the claim back.
        await _writeCallbackIntent(current);
        throw const AuthCallbackStorageUnavailable();
      }
      return ready;
    });
  }

  Future<AuthCallbackIntent> completeRecoveryIntent(
    AuthCallbackIntent claimed, {
    required String userId,
    required String serializedSession,
    required bool Function() isCurrent,
  }) async {
    await _requireIntent(claimed, AuthCallbackPhase.claimed);
    if (claimed.kind != AuthCallbackKind.passwordRecovery || claimed._isSave) {
      throw const AuthCallbackStorageUnavailable();
    }
    // Serialize an explicit proved candidate behind every SDK event write.
    await commitProvedCallbackSession(
      claimed,
      serializedSession: serializedSession,
      isCurrent: isCurrent,
    );
    final digest = sha256.convert(utf8.encode(serializedSession)).toString();
    final ready = claimed._advance(
      AuthCallbackPhase.recoveryReady,
      recoveryUser: userId,
      provedSession: digest,
    );
    await _writeSession(() async {
      await _requireIntent(claimed, AuthCallbackPhase.committed);
      if (!isCurrent() ||
          await _secretStore.read(
                SecureSupabaseAuthStorage.sessionStorageKey,
              ) !=
              serializedSession) {
        throw const AuthCallbackStorageUnavailable();
      }
      await _writeCallbackIntent(ready);
      if (!isCurrent()) throw const AuthCallbackStorageUnavailable();
      return false;
    });
    return ready;
  }

  /// Called only after the SDK candidate, profile and active partition prove
  /// this callback under the same account lease. SDK events cannot call this.
  Future<void> commitProvedCallbackSession(
    AuthCallbackIntent claimed, {
    required String serializedSession,
    required bool Function() isCurrent,
  }) async {
    if (utf8.encode(serializedSession).length > 64 * 1024) {
      throw const AuthCallbackStorageUnavailable();
    }
    if (claimed._isSave) {
      if (serializedSession != claimed.previousSession) {
        // The configured SDK's unpaused listener reserves FIFO positions
        // from microtasks. Join emitted events before reserving this position.
        await Future<void>(() {});
      }
      await _settleCallback(
        () => _commitRecoverySave(claimed, serializedSession, isCurrent),
      );
      return;
    }
    await _writeSession(() async {
      await _requireIntent(claimed, AuthCallbackPhase.claimed);
      final canonical = await _secretStore.read(
        SecureSupabaseAuthStorage.sessionStorageKey,
      );
      if (!isCurrent() ||
          (canonical != claimed.previousSession &&
              canonical != serializedSession)) {
        throw const AuthCallbackStorageUnavailable();
      }
      await _secretStore.write(
        SecureSupabaseAuthStorage.sessionStorageKey,
        serializedSession,
      );
      await _removeLegacyValue(legacySessionKey);
      if (!isCurrent()) throw const AuthCallbackStorageUnavailable();
      // This marker distinguishes a proved canonical promotion from a crash
      // during its actual write. A bare claimed promotion is never boot proof.
      final committed = claimed._advance(
        AuthCallbackPhase.committed,
        provedSession: sha256
            .convert(utf8.encode(serializedSession))
            .toString(),
      );
      await _writeCallbackIntent(committed);
      if (!isCurrent()) throw const AuthCallbackStorageUnavailable();
      return true;
    });
  }

  Future<_CallbackSettlement> _commitRecoverySave(
    AuthCallbackIntent claimed,
    String session,
    bool Function() isCurrent,
  ) async {
    final current = await _readCallbackIntent();
    if (current == null ||
        !current._isSave ||
        current.instance != claimed.instance ||
        current.phase != AuthCallbackPhase.claimed ||
        !_clock().isBefore(current.expiresAt)) {
      throw const AuthCallbackStorageUnavailable();
    }
    if (await _readSavePending(current) != null) {
      return _CallbackSettlement.superseded;
    }
    final canonical = await _secretStore.read(
      SecureSupabaseAuthStorage.sessionStorageKey,
    );
    final digest = _authDigest(session);
    final planned = current._plannedSessionDigest;
    if (_sessionPersistenceFailed ||
        !isCurrent() ||
        (planned != null && planned != digest) ||
        (canonical != current.previousSession &&
            (planned != digest || canonical != session))) {
      throw const AuthCallbackStorageUnavailable();
    }
    final promoted = current._advance(
      AuthCallbackPhase.claimed,
      plannedSession: digest,
    );
    if (planned == null) await _writeCallbackIntent(promoted);
    if (!isCurrent() || !_clock().isBefore(current.expiresAt)) {
      throw const AuthCallbackStorageUnavailable();
    }
    await _secretStore.write(
      SecureSupabaseAuthStorage.sessionStorageKey,
      session,
    );
    await _purgeLegacyValue(legacySessionKey);
    if (!isCurrent()) throw const AuthCallbackStorageUnavailable();
    await _writeCallbackIntent(
      promoted._advance(AuthCallbackPhase.committed, provedSession: digest),
    );
    if (!isCurrent()) throw const AuthCallbackStorageUnavailable();
    return _CallbackSettlement.canonical;
  }

  /// Known SDK rollback joins first. The originating snapshot may replace only
  /// this exact callback's proved candidate, never an unrelated newer session.
  /// A held successful commit whose proof was canceled is covered by the same
  /// exact candidate comparison; a mismatched canonical value remains debt.
  Future<void> discardCallbackCandidate(
    AuthCallbackIntent claimed, {
    String? expectedProvedCandidate,
    required bool Function() isCurrent,
  }) async {
    await _writeSession(() async {
      final current = await _readCallbackIntent();
      final canonical = await _secretStore.read(
        SecureSupabaseAuthStorage.sessionStorageKey,
      );
      if (current?.instance != claimed.instance ||
          current?._isSave == true ||
          (current?.phase != AuthCallbackPhase.claimed &&
              current?.phase != AuthCallbackPhase.committed &&
              current?.phase != AuthCallbackPhase.recoveryReady) ||
          !isCurrent() ||
          (canonical != claimed.previousSession &&
              (expectedProvedCandidate == null ||
                  canonical != expectedProvedCandidate))) {
        throw const AuthCallbackStorageUnavailable();
      }
      final prior = claimed.previousSession;
      if (prior == null) {
        await _secretStore.delete(SecureSupabaseAuthStorage.sessionStorageKey);
      } else {
        await _secretStore.write(
          SecureSupabaseAuthStorage.sessionStorageKey,
          prior,
        );
      }
      await _removeLegacyValue(legacySessionKey);
      if (!isCurrent()) throw const AuthCallbackStorageUnavailable();
      await _secretStore.delete(candidateStorageKey);
      return true;
    });
  }

  /// Quarantines GoTrue's post-PUT session mutation before dispatch. The
  /// immutable rollback snapshot here is the proved recovery session itself.
  Future<AuthCallbackIntent> beginRecoveryPasswordUpdate(
    AuthCallbackIntent recoveryReady, {
    required bool Function() isCurrent,
  }) async {
    late AuthCallbackIntent claimed;
    await _writeSession(() async {
      await _requireIntent(recoveryReady, AuthCallbackPhase.recoveryReady);
      final current = await _readCallbackIntent();
      final canonical = await _secretStore.read(
        SecureSupabaseAuthStorage.sessionStorageKey,
      );
      if (!isCurrent() ||
          canonical == null ||
          current?.kind != AuthCallbackKind.passwordRecovery ||
          current?.recoveryUserId?.trim().isNotEmpty != true ||
          sha256.convert(utf8.encode(canonical)).toString() !=
              current?.provedSessionDigest) {
        throw const AuthCallbackStorageUnavailable();
      }
      claimed = current!._advance(
        AuthCallbackPhase.claimed,
        originatingSession: canonical,
        version: 3,
      );
      await _secretStore.delete(candidateStorageKey);
      await _secretStore.delete(_pendingSaveStorageKey);
      if (!isCurrent() || !_clock().isBefore(current.expiresAt)) {
        throw const AuthCallbackStorageUnavailable();
      }
      await _writeCallbackIntent(claimed);
      if (!isCurrent()) throw const AuthCallbackStorageUnavailable();
      return false;
    });
    return claimed;
  }

  /// A definite provider refusal changed nothing, so the exact proved form may
  /// reopen. Any SDK event, planned promotion or session drift keeps the claim;
  /// null leaves that quarantine in place without reporting a storage failure.
  Future<AuthCallbackIntent?> restoreRecoveryAfterRefusedUpdate(
    AuthCallbackIntent recoveryReady,
    AuthCallbackIntent claimed, {
    required bool Function() isCurrent,
  }) async {
    // Join SDK events emitted from microtasks before reserving this position.
    await Future<void>(() {});
    AuthCallbackIntent? restored;
    await _writeSession(() async {
      final current = await _readCallbackIntent();
      final canonical = await _secretStore.read(
        SecureSupabaseAuthStorage.sessionStorageKey,
      );
      if (current == null ||
          !current._isSave ||
          current.instance != claimed.instance ||
          current.instance != recoveryReady.instance ||
          current.phase != AuthCallbackPhase.claimed ||
          current._plannedSessionDigest != null ||
          recoveryReady.phase != AuthCallbackPhase.recoveryReady ||
          recoveryReady._isSave ||
          recoveryReady.provedSessionDigest != current.provedSessionDigest ||
          _sessionPersistenceFailed ||
          !isCurrent() ||
          !_clock().isBefore(current.expiresAt) ||
          canonical == null ||
          canonical != current.previousSession ||
          _authDigest(canonical) != current.provedSessionDigest ||
          await _secretStore.read(candidateStorageKey) != null ||
          await _secretStore.read(_pendingSaveStorageKey) != null) {
        return false;
      }
      await _writeCallbackIntent(recoveryReady);
      if (!isCurrent()) {
        // The operation ended during the write: put the claim back.
        await _writeCallbackIntent(current);
        return false;
      }
      restored = recoveryReady;
      return false;
    });
    return restored;
  }

  Future<void> _retireRecoveryBeforeSessionChange(
    AuthCallbackIntent intent,
  ) async {
    final current = await _readCallbackIntent();
    if (current?.instance != intent.instance ||
        current?.phase != AuthCallbackPhase.recoveryReady) {
      throw const AuthCallbackStorageUnavailable();
    }
    final verifier = await getItem(key: verifierStorageKey);
    if (verifier != null &&
        sha256.convert(utf8.encode(verifier)).toString() !=
            current!.verifierDigest) {
      throw const AuthCallbackStorageUnavailable();
    }
    // A refresh, sign-out or later sign-in permanently retires this form before
    // the new canonical session can be visible to a subsequent process.
    await _removeFromBothStores(
      legacyKey: verifierStorageKey,
      secureKey: _pkceStorageKey(verifierStorageKey),
    );
    await _secretStore.delete(candidateStorageKey);
    await _secretStore.delete(intentStorageKey);
  }

  Future<void> retireCallbackIntent(AuthCallbackIntent intent) =>
      _settleCallback(() async {
        await initialize();
        if (_sessionPersistenceFailed) {
          throw const AuthCallbackStorageUnavailable();
        }
        final current = await _readCallbackIntent();
        if (current?.instance != intent.instance) {
          throw const AuthCallbackStorageUnavailable();
        }
        if (current!._isSave) return _retireRecoverySave(current);
        final verifier = await getItem(key: verifierStorageKey);
        // Never remove another intent's verifier, even during failed cleanup.
        if (verifier != null &&
            intent.verifierDigest != null &&
            sha256.convert(utf8.encode(verifier)).toString() !=
                intent.verifierDigest) {
          throw const AuthCallbackStorageUnavailable();
        }
        await removeItem(key: verifierStorageKey);
        await _secretStore.delete(candidateStorageKey);
        await _secretStore.delete(intentStorageKey);
        return _CallbackSettlement.retired;
      });

  Future<void> _requireIntent(
    AuthCallbackIntent expected,
    AuthCallbackPhase phase,
  ) async {
    final current = await _readCallbackIntent();
    if (current?.instance != expected.instance ||
        current?.phase != phase ||
        current?._version != expected._version ||
        !_clock().isBefore(expected.expiresAt)) {
      throw const AuthCallbackStorageUnavailable();
    }
  }

  Future<_CallbackSettlement> _retireRecoverySave(
    AuthCallbackIntent intent,
  ) async {
    if (await _readSavePending(intent) != null) {
      return _CallbackSettlement.superseded;
    }
    final canonical = await _secretStore.read(
      SecureSupabaseAuthStorage.sessionStorageKey,
    );
    if (intent.phase != AuthCallbackPhase.committed ||
        !_matchesSaveCanonical(intent, canonical) ||
        !await _ownsSaveVerifier(intent)) {
      throw const AuthCallbackStorageUnavailable();
    }
    await _purgeLegacyValue(legacySessionKey);
    await _removeSaveVerifierAndCandidate();
    try {
      await _secretStore.delete(intentStorageKey);
    } finally {
      // A clear already in the FIFO must join the strict handoff even if
      // journal deletion landed and its caller received an error.
      _recoverySaveHandoffs++;
    }
    return _CallbackSettlement.retired;
  }

  bool _matchesSaveCanonical(AuthCallbackIntent intent, String? canonical) {
    if (canonical == null) return false;
    if (intent.phase == AuthCallbackPhase.committed) {
      return _authDigest(canonical) == intent.provedSessionDigest;
    }
    return canonical == intent.previousSession ||
        _authDigest(canonical) == intent._plannedSessionDigest;
  }

  Future<bool> _ownsSaveVerifier(AuthCallbackIntent intent) async {
    final encrypted = await _secretStore.read(
      _pkceStorageKey(verifierStorageKey),
    );
    await _preferences.reload();
    final legacy = _preferences.get(verifierStorageKey);
    bool matches(Object? verifier) =>
        verifier == null ||
        (verifier is String && _authDigest(verifier) == intent.verifierDigest);
    return matches(encrypted) && matches(legacy);
  }

  Future<void> _removeSaveVerifierAndCandidate() async {
    await _purgeLegacyValue(verifierStorageKey);
    await _secretStore.delete(_pkceStorageKey(verifierStorageKey));
    await _secretStore.delete(candidateStorageKey);
  }

  AuthCallbackIntent? _decodeRecoverySave(String raw) {
    try {
      final intent = AuthCallbackIntent._decode(raw);
      return intent._isSave ? intent : null;
      // log-hygiene: ignore boot reconciliation reports invalid Save evidence after clearing it
    } on AuthCallbackStorageUnavailable {
      return null;
      // log-hygiene: ignore boot reconciliation reports malformed journals after clearing them
    } on FormatException {
      return null;
    }
  }

  Future<bool> _hasSaveEscape() async =>
      await _secretStore.read(_saveEscapeStorageKey) != null;

  Future<void> _reconcileRecoverySave(String? journal) async {
    var outcome = _SaveBootOutcome.retired;
    var firstRead = true;
    await _retrySaveBoot(() async {
      final raw = firstRead
          ? journal
          : await _secretStore.read(intentStorageKey);
      firstRead = false;
      final escaping = await _hasSaveEscape();
      if (escaping) {
        outcome = _SaveBootOutcome.escaped;
      } else if (raw != null) {
        outcome = await _replayRecoverySave(raw);
      }
      if (outcome == _SaveBootOutcome.escaped) {
        // Preserve the decision before canonical deletion can make this
        // indistinguishable from an ordinary replay of a pending clear.
        if (!escaping) await _secretStore.write(_saveEscapeStorageKey, '1');
        await _clearCanonicalSession();
        await _secretStore.delete(candidateStorageKey);
      }
      if (raw != null) await _secretStore.delete(intentStorageKey);
    });
    final escaped = outcome == _SaveBootOutcome.escaped;
    await _discardOrphanedSavePending(duringEscape: escaped);
    if (escaped) {
      await _retrySaveBoot(() => _secretStore.delete(_saveEscapeStorageKey));
    }
    if (outcome != _SaveBootOutcome.retired) {
      AppLogger.instance.event(
        LogEvents.storageAuthPersistenceDegraded,
        fields: {
          ...asyncFailureFields(
            const AuthCallbackStorageUnavailable(),
            source: 'secure_supabase_auth_storage',
            operation: 'reconcile_recovery_save',
            category: 'storage',
          ),
          'reason': LogValue.token(
            outcome == _SaveBootOutcome.escaped
                ? 'unprovable_save'
                : 'interrupted_promotion',
          ),
        },
      );
    }
  }

  Future<_SaveBootOutcome> _replayRecoverySave(String raw) async {
    final intent = _decodeRecoverySave(raw);
    if (intent == null) return _SaveBootOutcome.escaped;
    final encodedPending = await _secretStore.read(_pendingSaveStorageKey);
    final _PendingSave? pending;
    try {
      pending = encodedPending == null
          ? null
          : _PendingSave.decode(encodedPending, intent);
      // log-hygiene: ignore boot reconciliation reports malformed pending evidence after clearing it
    } on AuthCallbackStorageUnavailable {
      return _SaveBootOutcome.escaped;
    }
    final canonical = await _secretStore.read(
      SecureSupabaseAuthStorage.sessionStorageKey,
    );
    if ((!_matchesSaveCanonical(intent, canonical) &&
            (pending == null || canonical != pending.session)) ||
        !await _ownsSaveVerifier(intent)) {
      return _SaveBootOutcome.escaped;
    }
    final replacement = pending?.session;
    if (replacement != null && replacement != canonical) {
      await _secretStore.write(
        SecureSupabaseAuthStorage.sessionStorageKey,
        replacement,
      );
    }
    if (pending != null && replacement == null && canonical != null) {
      await _clearCanonicalSession();
    } else {
      await _purgeLegacyValue(legacySessionKey);
    }
    await _removeSaveVerifierAndCandidate();
    return pending == null &&
            intent.phase == AuthCallbackPhase.claimed &&
            canonical != intent.previousSession
        ? _SaveBootOutcome.rolledForward
        : _SaveBootOutcome.retired;
  }

  Future<void> _discardOrphanedSavePending({bool duringEscape = false}) async {
    try {
      await _retrySaveBoot(() async {
        if (await _secretStore.read(_pendingSaveStorageKey) != null) {
          await _secretStore.delete(_pendingSaveStorageKey);
        }
      });
    } on Object catch (error) {
      // The signed-out escape owns this boot's terminal diagnostic.
      if (duringEscape) return;
      AppLogger.instance.event(
        LogEvents.storageAuthPersistenceDegraded,
        fields: asyncFailureFields(
          error,
          source: 'secure_supabase_auth_storage',
          operation: 'discard_orphaned_save_pending',
          category: 'storage',
        ),
      );
    }
  }

  Future<void> _reconcileInterruptedAuthCallback() async {
    final intent = await _readCallbackIntent();
    final canonical = await _secretStore.read(
      SecureSupabaseAuthStorage.sessionStorageKey,
    );
    if (intent?.phase == AuthCallbackPhase.claimed &&
        canonical != intent?.previousSession) {
      // The actual promotion write may have completed before its proof marker.
      // Preserve both records and refuse startup, rather than adopt uncertainty
      // or overwrite a possibly newer proved session with an older snapshot.
      throw const AuthCallbackStorageUnavailable();
    }
    if ((intent?.phase == AuthCallbackPhase.committed ||
            intent?.phase == AuthCallbackPhase.recoveryReady) &&
        (canonical == null ||
            sha256.convert(utf8.encode(canonical)).toString() !=
                intent?.provedSessionDigest)) {
      throw const AuthCallbackStorageUnavailable();
    }
    // Never adopt a quarantined SDK event or restore an old snapshot at boot.
    // Canonical storage changes only through a completed proved commit or a
    // normal SDK write outside a claim. An orphan candidate has no authority.
    await _secretStore.delete(candidateStorageKey);
    if (intent == null) return;
    if (intent.phase == AuthCallbackPhase.claimed ||
        intent.phase == AuthCallbackPhase.committed ||
        intent.phase == AuthCallbackPhase.preparing ||
        !_clock().isBefore(intent.expiresAt) ||
        intent.kind == AuthCallbackKind.google) {
      final verifier = await _secretStore.read(
        _pkceStorageKey(verifierStorageKey),
      );
      if (verifier != null &&
          intent.verifierDigest != null &&
          sha256.convert(utf8.encode(verifier)).toString() !=
              intent.verifierDigest) {
        throw const AuthCallbackStorageUnavailable();
      }
      // A cold Google callback cannot authorize a retired foreground request.
      await _removeFromBothStores(
        legacyKey: verifierStorageKey,
        secureKey: _pkceStorageKey(verifierStorageKey),
      );
      await _secretStore.delete(intentStorageKey);
    }
  }
}
