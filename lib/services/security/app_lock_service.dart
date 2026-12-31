// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/config/locale_provider.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/utils/app_directories.dart';
import '../../l10n/app_localizations.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_service.dart';
import 'app_lock_snapshot_privacy.dart';

part 'app_lock_pin_security.dart';

/// App lock mode
enum AppLockMode {
  disabled('Disabled', 'No lock required'),
  pin('PIN', 'Use a 4-6 digit PIN'),
  biometric('Biometric', 'Use fingerprint or face');

  final String displayName;
  final String description;
  const AppLockMode(this.displayName, this.description);
}

/// App lock settings
class AppLockSettings {
  final AppLockMode mode;
  final bool lockOnBackground;
  final Duration lockDelay;

  const AppLockSettings({
    this.mode = AppLockMode.disabled,
    this.lockOnBackground = true,
    this.lockDelay = const Duration(seconds: 0),
  });

  AppLockSettings copyWith({
    AppLockMode? mode,
    bool? lockOnBackground,
    Duration? lockDelay,
  }) {
    return AppLockSettings(
      mode: mode ?? this.mode,
      lockOnBackground: lockOnBackground ?? this.lockOnBackground,
      lockDelay: lockDelay ?? this.lockDelay,
    );
  }

  bool get isEnabled => mode != AppLockMode.disabled;
  bool get requiresPin => mode == AppLockMode.pin;
  bool get requiresBiometric => mode == AppLockMode.biometric;
}

/// Immutable app-lock state exposed through Riverpod.
class AppLockState {
  final AppLockSettings settings;
  final bool isLocked;
  final bool biometricsAvailable;
  final bool isResolved;

  /// A settled failure keeps protected content covered until startup retries.
  final AsyncError<void>? startupFailure;

  /// Treat this optimistic default as unknown until
  /// [authenticationAvailabilityKnown] is true.
  final bool platformAuthenticationAvailable;
  final bool authenticationAvailabilityKnown;
  final bool appPinAvailable;

  /// Keeps the recovery explanation visible until it is acknowledged.
  final bool noCredentialNoticePending;

  const AppLockState({
    this.settings = const AppLockSettings(),
    this.isLocked = true,
    this.biometricsAvailable = false,
    this.isResolved = false,
    this.startupFailure,
    this.platformAuthenticationAvailable = true,
    this.authenticationAvailabilityKnown = false,
    this.appPinAvailable = false,
    this.noCredentialNoticePending = false,
  });

  AppLockState copyWith({
    AppLockSettings? settings,
    bool? isLocked,
    bool? biometricsAvailable,
    bool? isResolved,
    bool? platformAuthenticationAvailable,
    bool? authenticationAvailabilityKnown,
    bool? appPinAvailable,
    bool? noCredentialNoticePending,
  }) {
    return AppLockState(
      settings: settings ?? this.settings,
      isLocked: isLocked ?? this.isLocked,
      biometricsAvailable: biometricsAvailable ?? this.biometricsAvailable,
      isResolved: isResolved ?? this.isResolved,
      startupFailure: startupFailure,
      platformAuthenticationAvailable:
          platformAuthenticationAvailable ??
          this.platformAuthenticationAvailable,
      authenticationAvailabilityKnown:
          authenticationAvailabilityKnown ??
          this.authenticationAvailabilityKnown,
      appPinAvailable: appPinAvailable ?? this.appPinAvailable,
      noCredentialNoticePending:
          noCredentialNoticePending ?? this.noCredentialNoticePending,
    );
  }
}

/// Saving a PIN may have finished after the caller lost a reliable response.
///
/// The next app-lock read or app restart resolves the secure journal. Callers
/// must show an unknown result instead of claiming the save failed.
final class AppLockPinUpdateOutcomeUnknownException implements Exception {
  const AppLockPinUpdateOutcomeUnknownException(this.cause);

  final Object cause;

  @override
  String toString() => 'App-lock PIN update outcome is unknown';
}

/// Runs work that deliberately hands control to a platform activity.
///
/// Android runs the file picker, the photo picker and the camera in their own
/// activities, so ours pauses and resumes exactly like a user backgrounding
/// the app. Anything that launches one wraps the call in
/// [runTrustedPlatformInteraction] so app lock can tell the two apart.
abstract interface class TrustedPlatformInteractionRunner {
  Future<T> runTrustedPlatformInteraction<T>(Future<T> Function() action);
}

/// Service for managing app lock
class AppLockService extends Notifier<AppLockState>
    implements TrustedPlatformInteractionRunner {
  AppLockService({
    Future<bool> Function()? biometricAuthenticator,
    SecureStorageService? secureStorage,
    SharedPreferences? settingsPreferences,
    DateTime Function()? clock,
    MethodChannel? snapshotPrivacyChannel,
    Future<void> Function()? waitForPrivacyFrame,
  }) : _settingsPreferences = settingsPreferences,
       _biometricAuthenticator = biometricAuthenticator,
       _snapshotPrivacyChannel = snapshotPrivacyChannel,
       _waitForPrivacyFrame = waitForPrivacyFrame,
       _clock = clock ?? DateTime.now,
       _pinSecurity = _AppLockPinSecurity(
         secureStorage: secureStorage ?? SecureStorageService(),
         clock: clock ?? DateTime.now,
       );

  static const _modeKey = 'app_lock_mode';
  static const _noticePendingKey = 'app_lock_no_credential_notice_pending';
  static const _lockOnBackgroundKey = 'app_lock_on_background';
  static const _lockDelayKey = 'app_lock_delay';

  final SharedPreferences? _settingsPreferences;
  final LocalAuthentication _localAuth = LocalAuthentication();
  final Future<bool> Function()? _biometricAuthenticator;
  final _AppLockPinSecurity _pinSecurity;
  final MethodChannel? _snapshotPrivacyChannel;
  final Future<void> Function()? _waitForPrivacyFrame;
  final DateTime Function() _clock;
  bool _lifecycleAlive = false;
  AppLockSnapshotPrivacyBridge? _snapshotPrivacy;
  int _rejectedUnlockAttempts = 0;
  bool _freshPinRequired = false;
  bool _pinStateResolved = false;
  int _pinSetupGeneration = 0;
  int? _readyPinSetupGeneration;
  Future<void> _modeOperationTail = Future<void>.value();

  /// Set when the app goes to background (`paused`, or desktop `hidden`).
  /// A resume without a preceding pause — screenshot overlay, notification
  /// shade, permission dialog, any focus blip that only reaches `inactive` —
  /// must never lock, so the resume handler reads-and-clears this marker and
  /// bails when it is null. Unlocking uses a separate marker so screenshots
  /// cannot trigger another lock.
  DateTime? _backgroundedAt;

  /// True while we are showing the OS biometric prompt. That prompt backgrounds
  /// the app, which would otherwise arm lock-on-background and re-lock the very
  /// unlock the user just completed the instant the prompt dismisses. The
  /// lifecycle handlers ignore the pause/resume caused by our own prompt.
  bool _biometricPromptActive = false;
  bool _biometricPausePending = false;

  /// Active interactions retain their original deadlines. A pause receives
  /// its own bounded return permit, so settling a picker before OS resume does
  /// not lose either the short-return exemption or the actual away timestamp.
  final Map<Object, DateTime> _trustedPlatformInteractions = {};
  DateTime? _trustedPauseDeadline;
  Object? _backgroundPause;
  Timer? _trustedPauseTimer;

  /// Ceiling on a single trusted interaction. A picker whose future never
  /// completes — the Android photo picker can be killed under memory pressure
  /// without delivering a result — would otherwise disable lock-on-background
  /// for the rest of the process lifetime. Far longer than browsing a file
  /// tree takes, short enough that the hole cannot outlive the session.
  static const Duration _maxTrustedInteraction = Duration(minutes: 5);

  bool get _trustedInteractionActive => _trustedPlatformInteractions.isNotEmpty;

  /// Whether a self-launched platform activity is currently suppressing
  /// lock-on-background.
  @visibleForTesting
  bool get trustedInteractionActiveForTest => _trustedInteractionActive;

  @override
  Future<T> runTrustedPlatformInteraction<T>(
    Future<T> Function() action,
  ) async {
    final owner = Object();
    _trustedPlatformInteractions[owner] = _clock().add(_maxTrustedInteraction);
    void release() => _trustedPlatformInteractions.remove(owner);
    final watchdog = Timer(_maxTrustedInteraction, release);
    try {
      return await action();
    } finally {
      watchdog.cancel();
      release();
      // The exact paused window owns a separate deadline until its resume.
    }
  }

  @override
  AppLockState build() {
    _lifecycleAlive = true;
    ref.onDispose(() {
      _lifecycleAlive = false;
      _clearBackgroundPause();
      _trustedPlatformInteractions.clear();
    });
    final lifecycleObserver = _AppLockLifecycleObserver(this);
    WidgetsBinding.instance.addObserver(lifecycleObserver);
    ref.onDispose(
      () => WidgetsBinding.instance.removeObserver(lifecycleObserver),
    );
    if (Platform.isIOS || _snapshotPrivacyChannel != null) {
      final privacy = AppLockSnapshotPrivacyBridge(
        // The startup retry surface can be shown while chats remain covered.
        isResolved: () =>
            ref.mounted && (state.isResolved || state.startupFailure != null),
        currentState: () => state,
        channel:
            _snapshotPrivacyChannel ??
            const MethodChannel('com.marko.unboundchat/snapshot_privacy'),
        waitForFrame: _waitForPrivacyFrame,
        reportUnavailable: (error) => AppLogger.instance.event(
          LogEvents.settingsAppLockSnapshotBridgeUnavailable,
          fields: {
            'reason': LogValue.token('channel_unavailable'),
            'failureType': LogValue.errorType(error),
          },
        ),
      );
      _snapshotPrivacy = privacy;
      // Reconciliation observer was registered first. Its synchronous resume
      // decision precedes privacy's rendered-frame acknowledgement.
      privacy.start();
      ref.onDispose(privacy.dispose);
    }
    _loadSettings();
    return const AppLockState();
  }

  AppLockSettings get settings => state.settings;
  bool get isLocked => state.isLocked;
  bool get biometricsAvailable => state.biometricsAvailable;

  Future<void> _loadSettings() async {
    final prefs = await SharedPreferences.getInstance();

    var biometricsAvailable = false;
    var platformAuthenticationAvailable = true;
    var authenticationAvailabilityKnown = false;
    try {
      platformAuthenticationAvailable = await _localAuth.isDeviceSupported();
      biometricsAvailable =
          (await _localAuth.getAvailableBiometrics()).isNotEmpty;
      authenticationAvailabilityKnown = true;
    } catch (error, stackTrace) {
      // A platform error cannot prove the device has no credential.
      AppLogger.instance.event(
        LogEvents.settingsAppLockBiometricDegraded,
        fields: {'reason': LogValue.token('availability_unknown')},
        error: error,
        stackTrace: stackTrace,
      );
    }

    final savedMode = _readLockMode(prefs);
    final delay = prefs.get(_lockDelayKey);
    var settings = AppLockSettings(
      mode: savedMode ?? AppLockMode.disabled,
      lockOnBackground: prefs.get(_lockOnBackgroundKey) != false,
      lockDelay: Duration(seconds: delay is int ? delay : 0),
    );
    _freshPinRequired =
        savedMode == AppLockMode.disabled || _readFreshPinRequired(prefs);

    var appPinAvailable = false;
    try {
      final preparation = await _pinSecurity.prepareForMode(savedMode);
      final useDeviceAuth =
          savedMode == null &&
          preparation.mode == AppLockMode.disabled &&
          prefs.settingsLost &&
          authenticationAvailabilityKnown &&
          platformAuthenticationAvailable;
      settings = settings.copyWith(
        mode: useDeviceAuth ? AppLockMode.biometric : preparation.mode,
      );
      _freshPinRequired = preparation.freshPinRequired;
      appPinAvailable =
          !_freshPinRequired &&
          (savedMode == null || await _pinSecurity.hasPin(throwOnError: true));
      _pinStateResolved = true;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.storageSecureStorageKeyCheckDegraded,
        fields: {'keyClass': LogValue.token('app_lock_pin')},
        error: error,
        stackTrace: stackTrace,
      );
      // Defer unresolved choices to the existing startup retry flow.
      if (savedMode == null) {
        if (ref.mounted) {
          state = AppLockState(startupFailure: AsyncError(error, stackTrace));
          _snapshotPrivacy?.settingsChanged();
        }
        return;
      }
    }

    // build() kicks this load without awaiting it; the provider (or a test
    // container) can be disposed before the async gaps above resolve.
    if (!ref.mounted) return;
    state = AppLockState(
      settings: settings,
      isLocked: settings.isEnabled,
      biometricsAvailable: biometricsAvailable,
      platformAuthenticationAvailable: platformAuthenticationAvailable,
      authenticationAvailabilityKnown: authenticationAvailabilityKnown,
      appPinAvailable: appPinAvailable,
      isResolved: true,
      noCredentialNoticePending: prefs.get(_noticePendingKey) == true,
    );
    _snapshotPrivacy?.settingsChanged();
    _logLockSettings('load');
    if (settings.isEnabled) {
      AppLogger.instance.event(LogEvents.settingsAppLockEngagedObserved);
    }
  }

  Future<T> _serializeModeChange<T>(Future<T> Function() operation) async {
    final predecessor = _modeOperationTail;
    final release = Completer<void>();
    _modeOperationTail = release.future;
    await predecessor;
    try {
      return await operation();
    } finally {
      release.complete();
    }
  }

  void _invalidatePinSetup({bool requireFreshPin = true}) {
    _pinSetupGeneration++;
    _readyPinSetupGeneration = null;
    if (requireFreshPin) _freshPinRequired = true;
  }

  Future<void> setMode(AppLockMode mode) {
    // Invalidate before waiting behind another mode write. A late setup save
    // must see cancellation even when disabling is itself still queued.
    if (mode == AppLockMode.disabled ||
        (mode != AppLockMode.pin && _freshPinRequired)) {
      _invalidatePinSetup(requireFreshPin: _freshPinRequired);
    }
    return _serializeModeChange(() {
      if (mode == AppLockMode.disabled && state.isLocked) {
        throw StateError('Unlock before disabling app lock');
      }
      return _setMode(mode);
    });
  }

  Future<void> _setMode(AppLockMode mode) async {
    if (!state.isResolved) throw StateError('App-lock mode is unresolved');
    final previousMode = state.settings.mode;
    final nextSettings = state.settings.copyWith(mode: mode);

    if (mode == AppLockMode.pin && _freshPinRequired) {
      final setupGeneration = _readyPinSetupGeneration;
      if (setupGeneration == null) {
        throw StateError('A fresh app-lock PIN setup is required');
      }
      if (setupGeneration != _pinSetupGeneration) {
        throw StateError('A fresh app-lock PIN setup is not ready');
      }
      final activated = await _pinSecurity.activatePinSetup(
        previousMode: previousMode,
        isCurrent: () => setupGeneration == _pinSetupGeneration,
      );
      if (!activated || setupGeneration != _pinSetupGeneration) {
        await _pinSecurity.rollbackPinSetupActivation(previousMode);
        throw StateError('The app-lock PIN setup was cancelled');
      }
      _freshPinRequired = false;
      _readyPinSetupGeneration = null;
      state = state.copyWith(settings: nextSettings, appPinAvailable: true);
      return;
    }

    if (mode == AppLockMode.pin &&
        previousMode != AppLockMode.pin &&
        !await _pinSecurity.hasPin()) {
      _freshPinRequired = true;
      throw StateError('A usable app-lock PIN is required');
    }

    // Commit the choice before deleting the verifier when disabling.
    await _pinSecurity.saveMode(mode, freshPinRequired: _freshPinRequired);
    state = state.copyWith(
      settings: nextSettings,
      isLocked: mode == AppLockMode.disabled ? false : state.isLocked,
      appPinAvailable: mode == AppLockMode.disabled
          ? false
          : state.appPinAvailable,
    );
    if (mode == AppLockMode.disabled) {
      _freshPinRequired = true;
      try {
        await _pinSecurity.abandon();
      } catch (error, stackTrace) {
        // Disabled mode is already durable. The fresh-PIN marker prevents a
        // leftover verifier from becoming active while cleanup retries later.
        AppLogger.instance.event(
          LogEvents.storageSecureStorageKeyCheckDegraded,
          fields: {'keyClass': LogValue.token('app_lock_pin')},
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
  }

  void _logLockSettings(String operation) {
    AppLogger.instance.event(
      LogEvents.settingsSnapshotObserved,
      fields: {
        'operation': LogValue.token(operation),
        'mode': LogValue.token(state.settings.mode.name),
        'lockOnBackground': LogValue.flag(state.settings.lockOnBackground),
        'lockDelaySeconds': LogValue.count(state.settings.lockDelay.inSeconds),
      },
    );
  }

  Future<void> _saveLockSetting(
    String operation,
    Future<bool> Function(SharedPreferences) persist,
    AppLockSettings Function(AppLockSettings) update,
  ) => _serializeModeChange(() async {
    try {
      final prefs =
          _settingsPreferences ?? await SharedPreferences.getInstance();
      if (!await persist(prefs)) {
        throw StateError('App-lock setting was not saved');
      }
      if (!ref.mounted) return;
      state = state.copyWith(settings: update(state.settings));
      _logLockSettings(operation);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.storagePolicyMutationTimedOut
            : LogEvents.storagePolicyMutationDegraded,
        fields: asyncFailureFields(
          error,
          source: 'app_lock_service',
          operation: operation,
          category: 'storage',
        ),
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  });

  Future<void> setLockOnBackground(bool value) => _saveLockSetting(
    'lock_on_background',
    (prefs) => prefs.setBool(_lockOnBackgroundKey, value),
    (settings) => settings.copyWith(lockOnBackground: value),
  );

  Future<void> setLockDelay(Duration delay) => _saveLockSetting(
    'lock_delay',
    (prefs) => prefs.setInt(_lockDelayKey, delay.inSeconds),
    (settings) => settings.copyWith(lockDelay: delay),
  );

  Future<AppLockPinChangeProof?> authorizePinChange(
    String currentPin, {
    bool Function()? requestIsCurrent,
  }) async {
    if (!ref.mounted || !state.isResolved) return null;
    final identity = ref.read(localDataIdentityProvider);
    final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
    final generation = barrier.captureGeneration(identity);
    bool isCurrent() {
      if (!ref.mounted ||
          (requestIsCurrent != null && !requestIsCurrent()) ||
          ref.read(localDataIdentityProvider) != identity) {
        return false;
      }
      try {
        barrier.requireGeneration(identity, generation);
        return identical(
          ref.read(localDataWorkAdmissionBarrierProvider),
          barrier,
        );
        // log-hygiene: ignore expired authority is reported as a refused PIN change.
      } on LocalDataWorkAdmissionException {
        return false;
      }
    }

    return _pinSecurity.authorizeChange(currentPin, isCurrent);
  }

  Future<bool> setPin(
    String pin, {
    bool forSetup = false,
    AppLockPinChangeProof? changeProof,
    bool Function()? requestIsCurrent,
  }) async {
    if (!ref.mounted || !state.isResolved) return false;
    if (forSetup && state.settings.requiresPin) return false;
    if (pin.length < 4 || pin.length > 6) return false;
    if (!RegExp(r'^\d+$').hasMatch(pin)) return false;

    final identity = ref.read(localDataIdentityProvider);
    final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
    final graphGeneration = barrier.captureGeneration(identity);
    bool mutationIsCurrent() {
      if (!ref.mounted ||
          (requestIsCurrent != null && !requestIsCurrent()) ||
          ref.read(localDataIdentityProvider) != identity) {
        return false;
      }
      try {
        barrier.requireGeneration(identity, graphGeneration);
        return identical(
          ref.read(localDataWorkAdmissionBarrierProvider),
          barrier,
        );
        // log-hygiene: ignore revoked PIN authority is reported by
        // setPin's refused result.
      } on LocalDataWorkAdmissionException {
        return false;
      }
    }

    final isSetup = forSetup;
    final generation = isSetup ? ++_pinSetupGeneration : _pinSetupGeneration;
    if (isSetup) {
      _readyPinSetupGeneration = null;
      _freshPinRequired = true;
    }
    try {
      final saved = await _pinSecurity.setPin(
        pin,
        forSetup: isSetup,
        changeProof: changeProof,
        mutationIsCurrent: mutationIsCurrent,
      );
      if (saved && ref.mounted && generation == _pinSetupGeneration) {
        if (isSetup) {
          _readyPinSetupGeneration = generation;
        } else {
          _freshPinRequired = false;
          state = state.copyWith(appPinAvailable: true);
        }
      }

      return saved;
    } on AppLockPinSaveOutcomeUnknownException catch (error) {
      throw AppLockPinUpdateOutcomeUnknownException(error);
    }
  }

  /// Discards setup that was dismissed before PIN mode was enabled.
  ///
  /// Invalidate late save completions immediately, then serialize cleanup after
  /// their secure write. An existing active PIN change retains its explicitly
  /// unknown outcome; dismissing its dialog does not claim to undo that write.
  Future<void> discardUnconfirmedPinSetup() async {
    if (!state.isResolved || state.settings.requiresPin) return;
    _invalidatePinSetup();
    try {
      await _pinSecurity.abandon();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.storageSecureStorageKeyCheckDegraded,
        fields: {'keyClass': LogValue.token('app_lock_pin')},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Get the expected PIN length (defaults to 4 for backwards compatibility)
  Future<int> getPinLength() => _pinSecurity.getPinLength();

  /// Time left in the wrong-PIN delay when the last PIN attempt was refused
  /// without being checked, rounded up to whole milliseconds so a timer for it
  /// never fires early. Null after any other result of [unlock] or [verifyPin],
  /// and when the time left exceeds the longest back-off (the clock moved back).
  Duration? get blockedPinRetryDelay => _blockedPinRetryDelay;
  Duration? _blockedPinRetryDelay;

  Future<bool> verifyPin(String pin) async {
    _blockedPinRetryDelay = null;
    if (_freshPinRequired) return false;
    try {
      final result = await _pinSecurity.verify(pin);
      if (result.outcome == _PinVerificationOutcome.accepted) return true;
      if (result.attempt > _rejectedUnlockAttempts) {
        _rejectedUnlockAttempts = result.attempt;
      }
      if (result.outcome == _PinVerificationOutcome.blocked) {
        final wait = result.nextAllowedAt!.difference(_clock().toUtc());
        final delay = Duration(
          milliseconds: (wait.inMicroseconds + 999) ~/ 1000,
        );
        if (delay <= _AppLockPinSecurity._backoffs.last) {
          _blockedPinRetryDelay = delay;
        }
        AppLogger.instance.event(
          LogEvents.settingsAppLockUnlockBlocked,
          fields: {'attempt': LogValue.count(result.attempt)},
        );
        return false;
      }
      AppLogger.instance.event(
        LogEvents.settingsAppLockUnlockDegraded,
        fields: {'attempt': LogValue.count(result.attempt)},
      );
      return false;
    } catch (error, stackTrace) {
      _rejectedUnlockAttempts++;
      AppLogger.instance.event(
        LogEvents.settingsAppLockUnlockBlocked,
        fields: {'attempt': LogValue.count(_rejectedUnlockAttempts)},
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  Future<bool> hasPin() async {
    if (!state.isResolved) return false;
    if (state.settings.mode == AppLockMode.disabled || _freshPinRequired) {
      _invalidatePinSetup();
      try {
        await _pinSecurity.abandon();
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.storageSecureStorageKeyCheckDegraded,
          fields: {'keyClass': LogValue.token('app_lock_pin')},
          error: error,
          stackTrace: stackTrace,
        );
      }
      _freshPinRequired = true;
      return false;
    }
    final hasPin = await _pinSecurity.hasPin();
    if (!hasPin && !state.settings.requiresPin) {
      _invalidatePinSetup();
    }
    return hasPin;
  }

  Future<bool> authenticateWithBiometrics() async {
    try {
      final authenticated = await _authenticatePlatform();
      if (!authenticated) {
        _rejectedUnlockAttempts++;
        AppLogger.instance.event(
          LogEvents.settingsAppLockBiometricDegraded,
          fields: {
            'reason': LogValue.token('rejected'),
            'attempt': LogValue.count(_rejectedUnlockAttempts),
          },
        );
      }
      return authenticated;
    } catch (e, stackTrace) {
      _rejectedUnlockAttempts++;
      final reason = _biometricFailureReason(e);
      AppLogger.instance.event(
        LogEvents.settingsAppLockBiometricDegraded,
        fields: {
          'reason': LogValue.token(reason),
          'attempt': LogValue.count(_rejectedUnlockAttempts),
        },
      );
      if (_isBiometricLockout(e)) {
        AppLogger.instance.event(
          LogEvents.settingsAppLockUnlockBlocked,
          fields: {'attempt': LogValue.count(_rejectedUnlockAttempts)},
        );
      }
      // A dismissed prompt is an expected user or OS outcome, fully recorded
      // by the warning above; only a genuine platform failure is an error.
      if (!_isBiometricPromptDismissal(e)) {
        AppLogger.instance.event(
          LogEvents.authBiometricAuthenticationFailed,
          error: e,
          stackTrace: stackTrace,
        );
      }
      return false;
    }
  }

  Future<bool> _authenticatePlatform() async {
    // The OS prompt itself pauses the app. Keep that lifecycle guard for both
    // ordinary unlock and the recovery probe, including a successful probe.
    try {
      // Read the saved choice directly so a cold-start prompt does not race
      // the locale notifier's asynchronous load.
      final prefs = await SharedPreferences.getInstance();
      final language = prefs.getString('app_locale');
      final script = prefs.getString('app_locale_script');
      final locale = AppLocales.resolvePreferredLocales(
        language == null
            ? WidgetsBinding.instance.platformDispatcher.locales
            : [Locale.fromSubtags(languageCode: language, scriptCode: script)],
        AppLocalizations.supportedLocales,
      );
      final l10n = lookupAppLocalizations(locale);
      // biometricOnly defaults to false: the OS can offer its own credential.
      // Windows does not support biometricOnly: true.
      _biometricPromptActive = true;
      return await (_biometricAuthenticator?.call() ??
          _localAuth.authenticate(
            localizedReason: l10n.appLockAuthenticationReason,
          ));
    } finally {
      // Only an observed prompt pause owns a return exemption. Completion
      // without a pause must not discard the user's next real departure.
      _biometricPromptActive = false;
    }
  }

  Future<bool> unlock({
    String? pin,
    bool biometricAuthenticated = false,
  }) async {
    _blockedPinRetryDelay = null;
    if (!state.isResolved) {
      AppLogger.instance.event(
        LogEvents.settingsAppLockUnlockBlocked,
        fields: {'attempt': LogValue.count(_rejectedUnlockAttempts + 1)},
      );
      return false;
    }

    var authenticated = !state.settings.isEnabled;
    if (pin != null && state.settings.requiresBiometric) {
      try {
        // A saved app PIN must not bypass an existing platform credential.
        // Recheck now: the user may have added a device lock since startup.
        final supported = await _localAuth.isDeviceSupported();
        if (!ref.mounted) return false;
        state = state.copyWith(
          platformAuthenticationAvailable: supported,
          authenticationAvailabilityKnown: true,
        );
      } catch (error, stackTrace) {
        if (ref.mounted) {
          state = state.copyWith(authenticationAvailabilityKnown: false);
        }
        AppLogger.instance.event(
          LogEvents.settingsAppLockBiometricDegraded,
          fields: {'reason': LogValue.token('availability_unknown')},
          error: error,
          stackTrace: stackTrace,
        );
        return false;
      }
      if (!state.authenticationAvailabilityKnown ||
          state.platformAuthenticationAvailable) {
        return false;
      }
    }
    if (pin != null && state.settings.isEnabled) {
      authenticated = await verifyPin(pin);
      if (!authenticated) return false;
    } else if (state.settings.requiresPin) {
      return false;
    } else if (state.settings.requiresBiometric) {
      authenticated =
          biometricAuthenticated || await authenticateWithBiometrics();
      if (!authenticated) return false;
    }

    if (authenticated || !state.settings.isEnabled) {
      // A fresh unlock cancels any pending lock-on-background arm.
      _clearBackgroundPause();
      _rejectedUnlockAttempts = 0;
      state = state.copyWith(isLocked: false);
      AppLogger.instance.event(
        LogEvents.settingsAppLockUnlockOk,
        fields: {
          'method': LogValue.token(
            pin == null &&
                    (biometricAuthenticated || state.settings.requiresBiometric)
                ? 'biometric'
                : 'pin',
          ),
        },
      );
      return true;
    }

    return false;
  }

  /// Disables an unusable biometric lock only after both credential stores
  /// confirm absence. The caller must show the one-time explanation.
  Future<bool> recoverUnprotectedBiometricLock() {
    return _serializeModeChange(() async {
      if (!state.isResolved || !state.settings.requiresBiometric) {
        return false;
      }
      try {
        // Recheck at the point of recovery: credentials may have changed after
        // startup, and a failed secure-store read must never erase a real PIN.
        final supported = await _localAuth.isDeviceSupported();
        final biometrics =
            (await _localAuth.getAvailableBiometrics()).isNotEmpty;
        if (!_pinStateResolved) {
          final preparation = await _pinSecurity.prepareForMode(
            state.settings.mode,
          );
          _freshPinRequired = preparation.freshPinRequired;
        }
        final pinAvailable =
            !_freshPinRequired && await _pinSecurity.hasPin(throwOnError: true);
        if (!ref.mounted || !state.settings.requiresBiometric) return false;
        state = state.copyWith(
          platformAuthenticationAvailable: supported,
          biometricsAvailable: biometrics,
          appPinAvailable: pinAvailable,
          authenticationAvailabilityKnown: true,
        );
        _pinStateResolved = true;
        if (supported || biometrics || pinAvailable) return false;
        // Windows collapses busy, policy and missing-device states into
        // "unsupported". Only an explicit absence code proves recovery safe.
        try {
          final authenticated = await _authenticatePlatform();
          if (authenticated &&
              ref.mounted &&
              state.settings.requiresBiometric) {
            await unlock(biometricAuthenticated: true);
          }
          return false;
        } on LocalAuthException catch (error) {
          if (error.code != LocalAuthExceptionCode.noCredentialsSet &&
              error.code != LocalAuthExceptionCode.noBiometricsEnrolled) {
            rethrow;
          }
        }
        if (!ref.mounted || !state.settings.requiresBiometric) return false;
        // Save the explanation first: a kill after disabling must not lose it.
        final prefs = await SharedPreferences.getInstance();
        if (!await prefs.setBool(_noticePendingKey, true)) {
          throw StateError('App-lock recovery notice was not saved');
        }
        state = state.copyWith(noCredentialNoticePending: true);
        await _setMode(AppLockMode.disabled);
        AppLogger.instance.event(
          LogEvents.settingsAppLockBiometricDegraded,
          fields: {'reason': LogValue.token('no_credentials_lock_disabled')},
        );
        return true;
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.settingsAppLockBiometricDegraded,
          fields: {'reason': LogValue.token('recovery_unknown')},
          error: error,
          stackTrace: stackTrace,
        );
        return false;
      }
    });
  }

  /// Clears the durable explanation only after the user presses OK.
  Future<void> acknowledgeNoCredentialNotice() async {
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.remove(_noticePendingKey)) {
      throw StateError('App-lock recovery notice was not cleared');
    }
    if (ref.mounted) state = state.copyWith(noCredentialNoticePending: false);
  }

  void lock() {
    if (state.settings.isEnabled) {
      final wasLocked = state.isLocked;
      state = state.copyWith(isLocked: true);
      if (!wasLocked) {
        AppLogger.instance.event(LogEvents.settingsAppLockEngagedObserved);
      }
    }
  }

  /// The prompt was dismissed rather than failing: the user cancelled it
  /// (Android back/negative button, iOS cancel), chose the fallback, the OS
  /// cancelled it on backgrounding, or it expired waiting for the user.
  static bool _isBiometricPromptDismissal(Object error) {
    return error is LocalAuthException &&
        switch (error.code) {
          LocalAuthExceptionCode.userCanceled ||
          LocalAuthExceptionCode.systemCanceled ||
          LocalAuthExceptionCode.userRequestedFallback ||
          LocalAuthExceptionCode.timeout => true,
          _ => false,
        };
  }

  static bool _isBiometricLockout(Object error) {
    return error is LocalAuthException &&
        (error.code == LocalAuthExceptionCode.temporaryLockout ||
            error.code == LocalAuthExceptionCode.biometricLockout);
  }

  static String _biometricFailureReason(Object error) {
    if (error is! LocalAuthException) return 'unknown';
    return switch (error.code) {
      LocalAuthExceptionCode.authInProgress => 'auth_in_progress',
      LocalAuthExceptionCode.uiUnavailable => 'ui_unavailable',
      LocalAuthExceptionCode.userCanceled => 'user_canceled',
      LocalAuthExceptionCode.timeout => 'timeout',
      LocalAuthExceptionCode.systemCanceled => 'system_canceled',
      LocalAuthExceptionCode.noCredentialsSet => 'no_credentials',
      LocalAuthExceptionCode.noBiometricsEnrolled => 'not_enrolled',
      LocalAuthExceptionCode.noBiometricHardware => 'no_hardware',
      LocalAuthExceptionCode.biometricHardwareTemporarilyUnavailable =>
        'hardware_unavailable',
      LocalAuthExceptionCode.temporaryLockout => 'temporary_lockout',
      LocalAuthExceptionCode.biometricLockout => 'biometric_lockout',
      LocalAuthExceptionCode.userRequestedFallback => 'fallback_requested',
      LocalAuthExceptionCode.deviceError => 'device_error',
      LocalAuthExceptionCode.unknownError => 'unknown',
    };
  }

  /// Marks a biometric prompt as active without invoking the platform plugin,
  /// so the lifecycle-guard behavior can be exercised in tests. Production sets
  /// this only inside [authenticateWithBiometrics].
  @visibleForTesting
  void beginBiometricPromptForTest() {
    _biometricPromptActive = true;
  }

  void _clearBackgroundPause() {
    _backgroundedAt = null;
    _backgroundPause = null;
    _trustedPauseDeadline = null;
    _trustedPauseTimer?.cancel();
    _trustedPauseTimer = null;
  }

  void _engageAfterDelay(DateTime pausedAt) {
    if (state.settings.isEnabled &&
        state.settings.lockOnBackground &&
        _clock().difference(pausedAt) >= state.settings.lockDelay) {
      lock();
    }
  }

  void onAppPaused() {
    if (!_lifecycleAlive) return;
    if (_biometricPromptActive) {
      _biometricPausePending = true;
      return;
    }
    if (!state.settings.isEnabled || !state.settings.lockOnBackground) return;
    // Duplicate pause delivery must never renew an already admitted window.
    if (_backgroundedAt != null) return;
    final now = _clock();
    final pause = Object();
    _backgroundedAt = now;
    _backgroundPause = pause;
    DateTime? deadline;
    for (final candidate in _trustedPlatformInteractions.values) {
      if (candidate.isAfter(now) &&
          (deadline == null || candidate.isBefore(deadline))) {
        deadline = candidate;
      }
    }
    _trustedPauseDeadline = deadline;
    if (deadline != null) {
      _trustedPauseTimer = Timer(deadline.difference(now), () {
        if (!_lifecycleAlive || !identical(_backgroundPause, pause)) return;
        _trustedPauseTimer = null;
        _engageAfterDelay(now);
      });
    }
  }

  void onAppResumed() {
    if (!_lifecycleAlive) return;
    if (_biometricPausePending) {
      _biometricPausePending = false;
      _biometricPromptActive = false;
      // Do not clear a separately recorded departure after prompt completion.
      if (_backgroundedAt == null) return;
    }
    final pausedAt = _backgroundedAt;
    final deadline = _trustedPauseDeadline;
    _clearBackgroundPause();
    if (pausedAt == null) return;
    // A completed short picker retains permission only for this exact pause.
    if (deadline != null && _clock().isBefore(deadline)) return;
    _engageAfterDelay(pausedAt);
  }
}

class _AppLockLifecycleObserver with WidgetsBindingObserver {
  _AppLockLifecycleObserver(this._service);

  final AppLockService _service;
  AppLifecycleState _previous =
      WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final previous = _previous;
    _previous = state;
    if (state == previous) return;
    final desktop = Platform.isWindows || Platform.isMacOS || Platform.isLinux;
    if (state == AppLifecycleState.paused ||
        (desktop && state == AppLifecycleState.hidden)) {
      _service.onAppPaused();
    } else if (state == AppLifecycleState.resumed ||
        (desktop &&
            previous == AppLifecycleState.hidden &&
            state == AppLifecycleState.inactive)) {
      _service.onAppResumed();
    }
  }
}

/// Provider for app lock service
final appLockServiceProvider = NotifierProvider<AppLockService, AppLockState>(
  AppLockService.new,
);

/// Whether the persisted lock configuration has been read yet.
///
/// Distinct from [isAppLockedProvider] on purpose: before the settings load
/// the app must show neither protected content nor a PIN prompt, because it
/// does not yet know whether this user configured a lock at all. Callers gate
/// on this first and only then consult the lock state.
final isAppLockResolvedProvider = Provider<bool>((ref) {
  return ref.watch(appLockServiceProvider).isResolved;
});

/// Retry a settled failure only when startup explicitly waits again.
/// A pending read keeps its original owner throughout the slow startup UI.
Future<void> waitForStartupAppLock(ProviderContainer container) async {
  if (container.read(appLockServiceProvider).startupFailure != null) {
    container.invalidate(appLockServiceProvider);
  }
  final ready = Completer<void>();
  final subscription = container.listen(appLockServiceProvider, (_, next) {
    if (ready.isCompleted) return;
    final failure = next.startupFailure;
    if (failure != null) {
      ready.completeError(failure.error, failure.stackTrace);
    } else if (next.isResolved) {
      ready.complete();
    }
  }, fireImmediately: true);
  try {
    await ready.future;
  } finally {
    subscription.close();
  }
}

/// Provider for lock state
///
/// Unresolved counts as locked so no caller that checks only this provider can
/// expose protected content during startup.
final isAppLockedProvider = Provider<bool>((ref) {
  final state = ref.watch(appLockServiceProvider);
  return !state.isResolved ||
      state.isLocked ||
      (!state.settings.isEnabled && state.noCredentialNoticePending);
});

/// Provider for lock settings
final appLockSettingsProvider = Provider<AppLockSettings>((ref) {
  return ref.watch(appLockServiceProvider).settings;
});
