// SPDX-License-Identifier: MIT
part of 'app_lock_service.dart';

enum _PinVerificationOutcome { accepted, rejected, blocked }

final class _PinVerificationResult {
  const _PinVerificationResult(
    this.outcome,
    this.attempt, {
    this.nextAllowedAt,
  });

  final _PinVerificationOutcome outcome;
  final int attempt;

  /// For [_PinVerificationOutcome.blocked], when the running wrong-PIN delay
  /// ends and the next attempt will be checked.
  final DateTime? nextAllowedAt;
}

/// Fresh, single-use authority for this exact salted verifier and app owner.
/// It contains neither the PIN nor any reversible credential material.
final class AppLockPinChangeProof {
  AppLockPinChangeProof._(
    this._owner,
    this._revision,
    this._expiresAt,
    this._isCurrent,
  );
  final _AppLockPinSecurity _owner;
  final String _revision;
  final DateTime _expiresAt;
  final bool Function() _isCurrent;
  bool _used = false;
  bool _closed = false;

  void close() {
    _closed = true;
    _used = true;
  }
}

final class _AppLockPinSecurity {
  _AppLockPinSecurity({
    required SecureStorageService secureStorage,
    required DateTime Function() clock,
  }) : _secureStorage = secureStorage,
       _clock = clock;

  static const _legacyPinHashKey = 'app_lock_pin_hash';
  static const _legacyPinLengthKey = 'app_lock_pin_length';
  static const _freshPinRequiredKey = 'app_lock_pin_requires_fresh_setup';
  static const _pinSetupActivationKey =
      'app_lock_pin_setup_activation_previous_mode';
  static const _backoffs = <Duration>[
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 16),
    Duration(seconds: 30),
  ];

  final SecureStorageService _secureStorage;
  final DateTime Function() _clock;
  static Future<void>? _operationTail;

  Future<T> _serialized<T>(Future<T> Function() operation) async {
    final predecessor = _operationTail;
    final release = Completer<void>();
    final queued = release.future;
    _operationTail = queued;
    if (predecessor != null) {
      await predecessor;
    }
    try {
      return await operation();
    } finally {
      release.complete();
      // An idle queue owns no effect or callback zone. A newer queued owner
      // keeps its exact tail until its own operation actually settles.
      if (identical(_operationTail, queued)) {
        _operationTail = null;
      }
    }
  }

  Future<AppLockPinChangeProof?> authorizeChange(
    String pin,
    bool Function() isCurrent,
  ) => _serialized(() async {
    if (!isCurrent()) return null;
    final result = await _verify(pin);
    if (result.outcome != _PinVerificationOutcome.accepted || !isCurrent()) {
      return null;
    }
    final revision = await _secureStorage.readAppLockPinVerifierRevision();
    if (revision == null || !isCurrent()) return null;
    return AppLockPinChangeProof._(
      this,
      revision,
      _clock().add(const Duration(minutes: 2)),
      isCurrent,
    );
  });

  Future<bool> setPin(
    String pin, {
    required bool forSetup,
    AppLockPinChangeProof? changeProof,
    required bool Function() mutationIsCurrent,
  }) {
    return _serialized(() async {
      final preferences = await SharedPreferences.getInstance();
      final currentRevision = await _secureStorage
          .readAppLockPinVerifierRevision();
      final legacy = preferences.getString(_legacyPinHashKey);
      final activePinMode =
          preferences.getInt(AppLockService._modeKey) == AppLockMode.pin.index;
      if (!forSetup &&
          (activePinMode || currentRevision != null || legacy != null)) {
        final proof = changeProof;
        if (proof == null ||
            proof._used ||
            !identical(proof._owner, this) ||
            !_clock().isBefore(proof._expiresAt) ||
            !proof._isCurrent() ||
            currentRevision != proof._revision) {
          return false;
        }
        // An attempted journaled change consumes the authority even if storage
        // refuses; retries require another fresh verification.
        proof._used = true;
      } else if (changeProof != null) {
        return false;
      }
      if (forSetup) {
        await _requireInactivePinMode(preferences);
        // The durable rejection marker must win every crash before activation.
        await _markFreshPinRequired(preferences);
        await _removePreference(preferences, _pinSetupActivationKey);
      }
      final freshPinRequired =
          preferences.getBool(_freshPinRequiredKey) ?? false;
      bool current() =>
          mutationIsCurrent() &&
          (changeProof == null ||
              (!changeProof._closed &&
                  _clock().isBefore(changeProof._expiresAt) &&
                  changeProof._isCurrent()));
      if (!current()) return false;
      try {
        await _secureStorage.saveAppLockPinVerifier(
          pin,
          mutationIsCurrent: current,
        );
        // log-hygiene: ignore confirmed rollback is returned as false to the
        // existing PIN UI failure surface; uncertain storage errors propagate.
      } on AppLockPinMutationRevokedException {
        return false;
      }

      if (forSetup) {
        final matches = await _secureStorage.verifyAppLockPin(pin);
        if (matches != true) {
          throw StateError('The staged app-lock PIN could not be verified');
        }
      } else if (freshPinRequired) {
        try {
          await _removePreference(preferences, _pinSetupActivationKey);
          await _removePreference(preferences, _freshPinRequiredKey);
        } catch (error) {
          throw AppLockPinUpdateOutcomeUnknownException(error);
        }
      }

      try {
        await _removePreference(preferences, _legacyPinHashKey);
      } catch (error) {
        // A confirmed update must never leave an older legacy PIN as a future
        // fallback if secure storage later becomes unavailable.
        throw AppLockPinUpdateOutcomeUnknownException(error);
      }

      try {
        if (!await preferences.setInt(_legacyPinLengthKey, pin.length)) {
          throw StateError('App-lock PIN length was not saved');
        }
        await _secureStorage.deleteAppLockPinThrottle();
      } catch (error, stackTrace) {
        // The secure verifier is already committed. These compatibility and
        // cleanup writes cannot change which PIN is active.
        AppLogger.instance.event(
          LogEvents.storageSecureStorageKeyCheckDegraded,
          fields: {'keyClass': LogValue.token('app_lock_pin')},
          error: error,
          stackTrace: stackTrace,
        );
      }
      return true;
    });
  }

  Future<({AppLockMode mode, bool freshPinRequired})> prepareForMode(
    AppLockMode mode,
  ) {
    return _serialized(() async {
      final preferences = await SharedPreferences.getInstance();
      if (mode == AppLockMode.disabled) {
        await _requireInactivePinMode(preferences);
        await _markFreshPinRequired(preferences);
        await _removePreference(preferences, _pinSetupActivationKey);
        await _deleteAbandonedPinState(preferences);
        return (mode: mode, freshPinRequired: true);
      }

      await _secureStorage.reconcileAppLockPinVerifier();
      final activationModeIndex = preferences.getInt(_pinSetupActivationKey);
      if (activationModeIndex == null) {
        return (
          mode: mode,
          freshPinRequired: preferences.getBool(_freshPinRequiredKey) ?? false,
        );
      }
      if (activationModeIndex >= AppLockMode.values.length &&
          activationModeIndex < AppLockMode.values.length * 2) {
        final previousMode =
            AppLockMode.values[activationModeIndex - AppLockMode.values.length];
        if (previousMode == AppLockMode.pin) {
          throw const FormatException('App-lock PIN rollback is invalid');
        }
        await _markFreshPinRequired(preferences);
        if (!await preferences.setInt(
          AppLockService._modeKey,
          previousMode.index,
        )) {
          throw StateError('App-lock mode rollback was not saved');
        }
        await _removePreference(preferences, _pinSetupActivationKey);
        return (mode: previousMode, freshPinRequired: true);
      }
      if (activationModeIndex < 0 ||
          activationModeIndex >= AppLockMode.values.length) {
        throw const FormatException('App-lock PIN activation is invalid');
      }

      final previousMode = AppLockMode.values[activationModeIndex];
      if (previousMode == AppLockMode.pin) {
        throw const FormatException('App-lock PIN activation is invalid');
      }
      if (mode != AppLockMode.pin) {
        // The process stopped before PIN mode was committed. Keep the staged
        // verifier rejected and clear only the incomplete activation intent.
        await _markFreshPinRequired(preferences);
        await _removePreference(preferences, _pinSetupActivationKey);
        return (mode: mode, freshPinRequired: true);
      }

      if (!await _secureStorage.hasAppLockPinVerifier()) {
        // PIN mode cannot survive without a structurally valid verifier.
        if (!await preferences.setInt(
          AppLockService._modeKey,
          previousMode.index,
        )) {
          throw StateError('App-lock mode rollback was not saved');
        }
        await _markFreshPinRequired(preferences);
        await _removePreference(preferences, _pinSetupActivationKey);
        return (mode: previousMode, freshPinRequired: true);
      }

      // Durable PIN mode plus the activation intent proves that the explicit
      // transition crossed its commit point. Finish that same decision.
      await _removePreference(preferences, _freshPinRequiredKey);
      await _tryRemoveActivationIntent(preferences);
      return (mode: mode, freshPinRequired: false);
    });
  }

  Future<bool> activatePinSetup({
    required AppLockMode previousMode,
    required bool Function() isCurrent,
  }) {
    return _serialized(() async {
      final preferences = await SharedPreferences.getInstance();
      if (previousMode == AppLockMode.pin) {
        throw StateError('An active PIN cannot be staged as a new setup');
      }
      if (!isCurrent() ||
          !(preferences.getBool(_freshPinRequiredKey) ?? false)) {
        return false;
      }
      if (!await _secureStorage.hasAppLockPinVerifier()) {
        throw StateError('A usable app-lock PIN was not staged');
      }
      if (!await preferences.setInt(
        _pinSetupActivationKey,
        previousMode.index,
      )) {
        throw StateError('App-lock PIN activation was not prepared');
      }

      try {
        // The activation intent makes this removal recoverable. A restart in
        // the old mode restores the marker; a restart in PIN mode completes it.
        await _removePreference(preferences, _freshPinRequiredKey);
        if (!isCurrent()) {
          await _rollbackPinSetupActivation(preferences, previousMode);
          return false;
        }
        if (!await preferences.setInt(
          AppLockService._modeKey,
          AppLockMode.pin.index,
        )) {
          throw StateError('App-lock mode was not saved');
        }
        if (!isCurrent()) {
          await _rollbackPinSetupActivation(preferences, previousMode);
          return false;
        }
      } catch (error, stackTrace) {
        try {
          await _rollbackPinSetupActivation(preferences, previousMode);
        } catch (rollbackError, rollbackStackTrace) {
          AppLogger.instance.event(
            LogEvents.storageSecureStorageKeyCheckDegraded,
            fields: {'keyClass': LogValue.token('app_lock_pin')},
            error: rollbackError,
            stackTrace: rollbackStackTrace,
          );
        }
        Error.throwWithStackTrace(error, stackTrace);
      }

      await _tryRemoveActivationIntent(preferences);
      if (!isCurrent()) {
        await _rollbackPinSetupActivation(preferences, previousMode);
        return false;
      }
      return true;
    });
  }

  Future<void> rollbackPinSetupActivation(AppLockMode previousMode) {
    return _serialized(() async {
      final preferences = await SharedPreferences.getInstance();
      await _rollbackPinSetupActivation(preferences, previousMode);
    });
  }

  Future<void> abandon() {
    return _serialized(() async {
      final preferences = await SharedPreferences.getInstance();
      await _requireInactivePinMode(preferences);
      await _markFreshPinRequired(preferences);
      await _removePreference(preferences, _pinSetupActivationKey);
      await _deleteAbandonedPinState(preferences);
    });
  }

  Future<void> ensureFreshPinRequired() {
    return _serialized(() async {
      final preferences = await SharedPreferences.getInstance();
      await _markFreshPinRequired(preferences);
    });
  }

  Future<int> getPinLength() {
    return _serialized(() async {
      final preferences = await SharedPreferences.getInstance();
      if (preferences.getBool(_freshPinRequiredKey) ?? false) return 4;
      try {
        final secureLength = await _secureStorage.getAppLockPinLength();
        return secureLength ?? preferences.getInt(_legacyPinLengthKey) ?? 4;
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.storageSecureStorageKeyCheckDegraded,
          fields: {'keyClass': LogValue.token('app_lock_pin')},
          error: error,
          stackTrace: stackTrace,
        );
        return preferences.getInt(_legacyPinLengthKey) ?? 4;
      }
    });
  }

  Future<bool> hasPin({bool throwOnError = false}) {
    return _serialized(() async {
      final preferences = await SharedPreferences.getInstance();
      if (preferences.getBool(_freshPinRequiredKey) ?? false) {
        try {
          await _deleteAbandonedPinState(preferences);
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.storageSecureStorageKeyCheckDegraded,
            fields: {'keyClass': LogValue.token('app_lock_pin')},
            error: error,
            stackTrace: stackTrace,
          );
        }
        return false;
      }
      try {
        if (await _secureStorage.hasAppLockPinVerifier()) return true;
        return preferences.getString(_legacyPinHashKey) != null;
      } catch (error, stackTrace) {
        if (throwOnError) rethrow;
        AppLogger.instance.event(
          LogEvents.storageSecureStorageKeyCheckDegraded,
          fields: {'keyClass': LogValue.token('app_lock_pin')},
          error: error,
          stackTrace: stackTrace,
        );
        return false;
      }
    });
  }

  Future<_PinVerificationResult> verify(String pin) =>
      _serialized(() => _verify(pin));

  Future<_PinVerificationResult> _verify(String pin) async {
    final preferences = await SharedPreferences.getInstance();
    if (preferences.getBool(_freshPinRequiredKey) ?? false) {
      return const _PinVerificationResult(_PinVerificationOutcome.rejected, 0);
    }

    final now = _clock().toUtc();
    final throttle = await _secureStorage.readAppLockPinThrottle();
    if (throttle != null && now.isBefore(throttle.nextAllowedAt)) {
      return _PinVerificationResult(
        _PinVerificationOutcome.blocked,
        throttle.failedAttempts,
        nextAllowedAt: throttle.nextAllowedAt,
      );
    }

    final attempt = ((throttle?.failedAttempts ?? 0) + 1).clamp(1, 30);
    final backoffIndex = (attempt - 1).clamp(0, _backoffs.length - 1);
    await _secureStorage.writeAppLockPinThrottle(
      failedAttempts: attempt,
      nextAllowedAt: now.add(_backoffs[backoffIndex]),
    );

    final secureMatch = await _secureStorage.verifyAppLockPin(pin);
    if (secureMatch != null) {
      if (!secureMatch) {
        return _PinVerificationResult(
          _PinVerificationOutcome.rejected,
          attempt,
        );
      }
      await _finishSuccessfulVerification();
      return _PinVerificationResult(_PinVerificationOutcome.accepted, attempt);
    }

    final legacyHash = preferences.getString(_legacyPinHashKey);
    if (legacyHash == null || !_legacyPinMatches(pin, legacyHash)) {
      return _PinVerificationResult(_PinVerificationOutcome.rejected, attempt);
    }

    // The legacy digest stays authoritative until the stronger verifier is
    // written and read back. A crash in between leaves a safe retry path.
    await _secureStorage.saveAppLockPinVerifier(pin);
    await _finishSuccessfulVerification(preferences: preferences);
    return _PinVerificationResult(_PinVerificationOutcome.accepted, attempt);
  }

  Future<void> _finishSuccessfulVerification({
    SharedPreferences? preferences,
  }) async {
    final store = preferences ?? await SharedPreferences.getInstance();
    await _removePreference(store, _legacyPinHashKey);
    await _secureStorage.deleteAppLockPinThrottle();
  }

  Future<void> _markFreshPinRequired(SharedPreferences preferences) async {
    if (!await preferences.setBool(_freshPinRequiredKey, true)) {
      throw StateError('Fresh app-lock PIN requirement was not saved');
    }
  }

  Future<void> _rollbackPinSetupActivation(
    SharedPreferences preferences,
    AppLockMode previousMode,
  ) async {
    if (!await preferences.setInt(
      _pinSetupActivationKey,
      AppLockMode.values.length + previousMode.index,
    )) {
      throw StateError('App-lock PIN rollback was not prepared');
    }
    await _markFreshPinRequired(preferences);
    if (!await preferences.setInt(
      AppLockService._modeKey,
      previousMode.index,
    )) {
      throw StateError('App-lock mode rollback was not saved');
    }
    await _removePreference(preferences, _pinSetupActivationKey);
  }

  Future<void> _tryRemoveActivationIntent(SharedPreferences preferences) async {
    try {
      await _removePreference(preferences, _pinSetupActivationKey);
    } catch (error, stackTrace) {
      // PIN mode and its verifier are already durable. A leftover intent only
      // asks startup to confirm the same completed activation again.
      AppLogger.instance.event(
        LogEvents.storageSecureStorageKeyCheckDegraded,
        fields: {'keyClass': LogValue.token('app_lock_pin')},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _requireInactivePinMode(SharedPreferences preferences) async {
    if (preferences.getInt(AppLockService._modeKey) != AppLockMode.pin.index) {
      return;
    }
    final activation = preferences.getInt(_pinSetupActivationKey);
    if (activation == null ||
        activation < 0 ||
        activation >= AppLockMode.values.length * 2) {
      throw StateError('An active app-lock PIN cannot be discarded');
    }
    final previousMode =
        AppLockMode.values[activation % AppLockMode.values.length];
    if (previousMode == AppLockMode.pin) {
      throw const FormatException('App-lock PIN activation is invalid');
    }
    // A failed activation may have persisted PIN mode while the service still
    // shows its old mode. Restore that mode before erasing either the recovery
    // intent or the verifier; otherwise a retry can leave a locked app with no
    // usable credential. Failed rollback must leave both records intact.
    await _rollbackPinSetupActivation(preferences, previousMode);
  }

  Future<void> _deleteAbandonedPinState(SharedPreferences preferences) async {
    await _requireInactivePinMode(preferences);
    await _secureStorage.deleteAppLockPinVerifier();
    await _secureStorage.deleteAppLockPinThrottle();
    await _removePreference(preferences, _legacyPinHashKey);
    await _removePreference(preferences, _legacyPinLengthKey);
  }

  static bool _legacyPinMatches(String pin, String expectedHash) {
    final candidateHash = sha256.convert(utf8.encode(pin)).toString();
    var difference = candidateHash.length ^ expectedHash.length;
    final length = candidateHash.length > expectedHash.length
        ? candidateHash.length
        : expectedHash.length;
    for (var index = 0; index < length; index++) {
      final candidate = index < candidateHash.length
          ? candidateHash.codeUnitAt(index)
          : 0;
      final expected = index < expectedHash.length
          ? expectedHash.codeUnitAt(index)
          : 0;
      difference |= candidate ^ expected;
    }
    return difference == 0;
  }

  static Future<void> _removePreference(
    SharedPreferences preferences,
    String key,
  ) async {
    if (!preferences.containsKey(key)) return;
    final removed = await preferences.remove(key);
    if (!removed && preferences.containsKey(key)) {
      throw StateError('App-lock legacy preference was not removed');
    }
  }
}
