// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_canvas.dart';
import '../../../../shared/widgets/lock_overlay.dart';
import '../../../../shared/widgets/open_rail/animated_ub_logo.dart';
import '../../../../shared/widgets/open_rail/pixel_field.dart';
import '../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../../../shared/widgets/open_rail/pixel_fx_anchor.dart';
import '../../data/providers/settings_service_providers.dart';
import '../widgets/pin_pad.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

void _runLockFailureHaptic() {
  unawaited(
    _handleLockFailureHaptic().catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        fields: {'action': LogValue.token('haptic_heavy')},
        error: error,
        stackTrace: stackTrace,
      );
    }),
  );
}

Future<void> _handleLockFailureHaptic() async {
  try {
    await HapticFeedback.heavyImpact();
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.uiActionFailed,
      fields: {'action': LogValue.token('haptic_heavy')},
      error: error,
      stackTrace: stackTrace,
    );
  }
}

class LockScreen extends ConsumerStatefulWidget {
  final VoidCallback onUnlock;

  const LockScreen({super.key, required this.onUnlock});

  @override
  ConsumerState<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends ConsumerState<LockScreen>
    with WidgetsBindingObserver {
  final _pinDotsKey = GlobalKey();
  String _pin = '';
  String? _error;
  bool _wrong = false;
  bool _verifying = false;
  bool _completed = false;
  bool _exiting = false;
  bool _isAuthenticating = false;
  bool _noCredentialNotice = false;
  VoidCallback? _noticeRelease;
  int _expectedPinLength = 4;

  /// A PIN waiting out the wrong-PIN delay: completes with true when the delay
  /// ends, or with false when the user leaves the app first.
  Completer<bool>? _pinRecheck;
  Timer? _pinRecheckTimer;

  /// Counts departures (`paused`/`hidden`), so a PIN attempt can tell whether
  /// the user left while its first check was still running.
  int _departures = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadPinLength();
    // Android shows the current Flutter frame behind its biometric dialog.
    // Starting authentication here can cover the last chat frame before the
    // opaque lock screen has painted. Wait for that first lock frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_tryBiometric());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancelPinRecheck();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Leaving the app (`hidden` precedes `paused`; desktop stops at `hidden`)
    // drops a PIN waiting out the delay, so it can never unlock after the
    // return. The user enters it again; the service keeps its delay and count.
    if (state != AppLifecycleState.paused &&
        state != AppLifecycleState.hidden) {
      return;
    }
    _departures++;
    if (_cancelPinRecheck()) _dropPin();
  }

  /// Whether the user left since [departures] was read, or is away now. Only a
  /// departure counts, as for the service: `inactive` stays on the screen.
  bool _leftSince(int departures) {
    final state = WidgetsBinding.instance.lifecycleState;
    return _departures != departures ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached;
  }

  /// Forgets a PIN that waited out the delay without failure feedback: the
  /// user enters it again, and the service keeps its delay and count.
  void _dropPin() {
    if (!mounted) return;
    setState(() {
      _pin = '';
      _verifying = false;
    });
  }

  bool _cancelPinRecheck() {
    final recheck = _pinRecheck;
    if (recheck == null) return false;
    _pinRecheck = null;
    _pinRecheckTimer?.cancel();
    _pinRecheckTimer = null;
    recheck.complete(false);
    return true;
  }

  Future<void> _loadPinLength() async {
    final service = ref.read(appLockServiceProvider.notifier);
    final length = await service.getPinLength();
    if (mounted) {
      setState(() => _expectedPinLength = length);
    }
  }

  Future<void> _tryBiometric() async {
    if (_isAuthenticating || _completed || _noCredentialNotice) return;
    final service = ref.read(appLockServiceProvider.notifier);
    final state = ref.read(appLockServiceProvider);
    if (!state.settings.isEnabled && state.noCredentialNoticePending) {
      setState(() => _noCredentialNotice = true);
      return;
    }
    final settings = state.settings;
    if (!settings.requiresBiometric) return;
    setState(() => _isAuthenticating = true);
    final release = LockOverlay.retain(context);
    try {
      final recovered = await service.recoverUnprotectedBiometricLock();
      if (!mounted) return;
      if (recovered) {
        // This surface lives above the Navigator. Keep its cover until the
        // user reads and acknowledges the explanation inside the surface.
        _noticeRelease = release;
        setState(() => _noCredentialNotice = true);
        return;
      }
      final state = ref.read(appLockServiceProvider);
      if (!state.isLocked) {
        await _finishUnlock();
        return;
      }
      if (!state.platformAuthenticationAvailable ||
          !state.authenticationAvailabilityKnown) {
        return;
      }
      final success = await service.authenticateWithBiometrics();
      if (!mounted) return;
      if (success) {
        final unlocked = await service.unlock(biometricAuthenticated: true);
        if (mounted && unlocked) await _finishUnlock();
      }
    } finally {
      if (mounted) setState(() => _isAuthenticating = false);
      if (_noticeRelease != release) release();
    }
  }

  Future<void> _acknowledgeNoCredentialNotice() async {
    if (_completed || _verifying) return;
    setState(() => _verifying = true);
    // Keep the cover while clearing the flag and finishing the existing exit.
    final release = _noticeRelease ?? LockOverlay.retain(context);
    try {
      await ref
          .read(appLockServiceProvider.notifier)
          .acknowledgeNoCredentialNotice();
      if (!mounted) return;
      await _finishUnlock();
      release();
      _noticeRelease = null;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        fields: {'action': LogValue.token('lock_notice_acknowledge')},
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        setState(() {
          _error = AppLocalizations.of(context)!.appLockUnlockFailed;
        });
      }
      release();
    } finally {
      if (mounted) setState(() => _verifying = false);
    }
  }

  void _onDigitPressed(String digit) {
    if (!_verifying && !_completed && _pin.length < _expectedPinLength) {
      setState(() {
        _pin += digit;
        _error = null;
      });

      if (_pin.length == _expectedPinLength) {
        _verifyPin();
      }
    }
  }

  void _onBackspace() {
    if (!_verifying && _pin.isNotEmpty) {
      setState(() {
        _pin = _pin.substring(0, _pin.length - 1);
        _error = null;
      });
    }
  }

  Future<void> _verifyPin() async {
    if (_verifying || _completed) return;
    setState(() => _verifying = true);
    final service = ref.read(appLockServiceProvider.notifier);
    final pin = _pin;
    final departures = _departures;
    var waitedOutDelay = false;
    late bool unlocked;
    while (true) {
      final release = LockOverlay.retain(context);
      try {
        unlocked = await service.unlock(pin: pin);
        if (unlocked && waitedOutDelay && _leftSince(departures)) {
          // The user left while the delayed check ran. Its unlock also
          // cleared the lock-on-leaving arm, so lock again before any frame
          // and drop the PIN, as for any departure during the wait.
          service.lock();
          _dropPin();
          return;
        }
        if (mounted && unlocked) await _finishUnlock();
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.uiActionFailed,
          fields: {'action': LogValue.token('pin_unlock')},
          error: error,
          stackTrace: stackTrace,
        );
        if (mounted) {
          setState(() {
            _pin = '';
            _verifying = false;
            _error = AppLocalizations.of(context)!.appLockUnlockFailed;
          });
        }
        return;
      } finally {
        release();
      }
      if (!mounted) return;
      // A PIN refused only because the wrong-PIN delay was running was never
      // checked. Keep the pad disabled and check the same PIN once, after the
      // delay, unless the user leaves first; the service still enforces the
      // delay itself. A departure while the first check ran also counts: a
      // wait armed in the background could unlock while the user is away.
      final retryDelay = service.blockedPinRetryDelay;
      if (unlocked || retryDelay == null || waitedOutDelay) break;
      if (_leftSince(departures)) {
        _dropPin();
        return;
      }
      waitedOutDelay = true;
      final recheck = _pinRecheck = Completer<bool>();
      _pinRecheckTimer = Timer(retryDelay, () {
        _pinRecheck = null;
        _pinRecheckTimer = null;
        recheck.complete(true);
      });
      if (!await recheck.future || !mounted || _completed) return;
      if (_leftSince(departures)) {
        _dropPin();
        return;
      }
    }

    if (!unlocked) {
      setState(() {
        _error = AppLocalizations.of(context)!.appLockUnlockFailed;
        _wrong = true;
      });
      _runLockFailureHaptic();
      await Future<void>.delayed(
        AppMotion.accessible(context, AppMotionFx.pinWrongClear),
      );
      if (!mounted) return;
      setState(() {
        _pin = '';
        _wrong = false;
        _verifying = false;
      });
      return;
    }
  }

  Future<void> _finishUnlock() async {
    if (_completed) return;
    _completed = true;
    if (!AppMotion.reduce(context)) {
      final logo = PixelFxAnchor.rectOf(PixelFxAnchorId.lockLogo);
      if (logo != null) PixelFx.burst(context, logo.center, PixelBurst.unlock);
      // Authentication has succeeded; decoration must not delay access.
      // The retained opaque cover stays up for this one short exit only.
      setState(() => _exiting = true);
      await Future<void>.delayed(AppMotion.fast);
    }
    if (mounted) widget.onUnlock();
  }

  Future<void> _onBiometricPressed() async {
    final service = ref.read(appLockServiceProvider.notifier);
    final l10n = AppLocalizations.of(context)!;
    final state = ref.read(appLockServiceProvider);
    final failureMessage =
        state.authenticationAvailabilityKnown && !state.biometricsAvailable
        ? l10n.appLockUnlockFailed
        : l10n.biometricAuthenticationFailed;

    setState(() => _isAuthenticating = true);
    final (
      success,
      error,
      stackTrace,
    ) = await Future<bool>.sync(service.authenticateWithBiometrics)
        .then<(bool, Object?, StackTrace?)>(
          (success) => (success, null, null),
          onError: (Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.uiSectionUnavailable,
              fields: {
                'entityKind': LogValue.token('lock_screen'),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              },
              error: error,
            );
            return (false, error, stackTrace);
          },
        );
    if (!mounted) return;

    setState(() => _isAuthenticating = false);
    if (error != null) {
      AppLogger.instance.event(
        LogEvents.authBiometricAuthenticationFailed,
        error: error,
        stackTrace: stackTrace,
      );
      setState(() => _error = failureMessage);
    } else if (success) {
      final release = LockOverlay.retain(context);
      try {
        final unlocked = await service.unlock(biometricAuthenticated: true);
        if (mounted && unlocked) await _finishUnlock();
      } finally {
        release();
      }
    } else {
      // The service already logged the classified reason; a cancel must not
      // add an error line here.
      setState(() => _error = failureMessage);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final state = ref.watch(appLockServiceProvider);
    final settings = state.settings;
    final showPin =
        settings.requiresPin ||
        (state.appPinAvailable &&
            state.authenticationAvailabilityKnown &&
            !state.platformAuthenticationAvailable);
    final deviceFallback =
        state.authenticationAvailabilityKnown &&
        !state.biometricsAvailable &&
        state.platformAuthenticationAvailable;
    final retryPlatform =
        !state.authenticationAvailabilityKnown ||
        !state.platformAuthenticationAvailable;
    final platformLabel = retryPlatform
        ? l10n.retry
        : Platform.isWindows
        ? l10n.unlockWithWindowsHello
        : deviceFallback
        ? l10n.unlockWithDeviceCredential
        : l10n.unlockWithBiometrics;

    // The lock is above the Router's focus scope, so it needs its own entry
    // point for keyboard traversal while protected content cannot take focus.
    return FocusScope(
      autofocus: true,
      child: AppCanvas(
        tone: AppCanvasTone.atmospheric,
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: PixelField(
            child: SafeArea(
              child: LayoutBuilder(
                builder: (context, constraints) => SingleChildScrollView(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: constraints.maxHeight,
                    ),
                    child: AnimatedOpacity(
                      opacity: _exiting ? 0 : 1,
                      duration: AppMotion.accessible(context, AppMotion.fast),
                      curve: AppMotion.easeInOut,
                      child: AnimatedScale(
                        scale: _exiting ? 1.06 : 1,
                        duration: AppMotion.accessible(context, AppMotion.fast),
                        curve: AppMotion.easeInOut,
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsetsDirectional.symmetric(
                              horizontal: AppSpacing.l,
                              vertical: AppSpacing.xxl,
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const PixelFxAnchor(
                                  id: PixelFxAnchorId.lockLogo,
                                  child: AnimatedUbLogo(
                                    dimension: 88,
                                    intro: true,
                                    alive: true,
                                  ),
                                ),
                                const SizedBox(height: 36),
                                Text(
                                  _noCredentialNotice
                                      ? l10n.appLockTurnedOff
                                      : l10n.lockScreenTitle,
                                  style: AppTypography.stubTitleSerif.copyWith(
                                    color: context.chroma.textPrimary,
                                  ),
                                  textAlign: TextAlign.center,
                                ),
                                const SizedBox(height: 16),
                                if (_noCredentialNotice ||
                                    _error != null ||
                                    !deviceFallback)
                                  Semantics(
                                    liveRegion:
                                        _noCredentialNotice || _error != null,
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(
                                        maxWidth: AppLayout.onboardingColumn,
                                      ),
                                      child: Text(
                                        _noCredentialNotice
                                            ? (Theme.of(context).platform ==
                                                      TargetPlatform.windows
                                                  ? l10n.appLockNoWindowsHelloNotice
                                                  : l10n.appLockNoCredentialsNotice)
                                            : _error ??
                                                  (showPin
                                                      ? l10n.enterYourPin
                                                      : retryPlatform
                                                      ? l10n.appLockUnlockFailed
                                                      : Platform.isWindows
                                                      ? l10n.useWindowsHello
                                                      : l10n.useBiometricsToUnlock),
                                        style: AppTypography.stubBody.copyWith(
                                          color: _error == null
                                              ? context.chroma.textTertiary
                                              : context.chroma.danger,
                                        ),
                                        textAlign: TextAlign.center,
                                      ),
                                    ),
                                  ),
                                if (_noCredentialNotice && _error != null)
                                  Semantics(
                                    liveRegion: true,
                                    child: Text(
                                      _error!,
                                      style: AppTypography.stubBody.copyWith(
                                        color: context.chroma.danger,
                                      ),
                                      textAlign: TextAlign.center,
                                    ),
                                  ),
                                const SizedBox(height: 24),
                                if (_noCredentialNotice)
                                  Interactive(
                                    style: InteractiveStyle.cta,
                                    semanticLabel: MaterialLocalizations.of(
                                      context,
                                    ).okButtonLabel,
                                    onTap: _acknowledgeNoCredentialNotice,
                                    child: ExcludeSemantics(
                                      child: Text(
                                        MaterialLocalizations.of(
                                          context,
                                        ).okButtonLabel,
                                      ),
                                    ),
                                  ),
                                if (!_noCredentialNotice &&
                                    showPin &&
                                    !_isAuthenticating)
                                  PinPad(
                                    dotsKey: _pinDotsKey,
                                    length: _expectedPinLength,
                                    entered: _pin.length,
                                    wrong: _wrong,
                                    enabled: !_verifying && !_completed,
                                    onDigit: _onDigitPressed,
                                    onBackspace: _onBackspace,
                                    backspaceLabel: l10n.lockScreenBackspace,
                                  ),
                                if (_isAuthenticating)
                                  CircularProgressIndicator(
                                    color: context.chroma.accent,
                                  ),
                                if (settings.requiresBiometric &&
                                    !showPin &&
                                    !_isAuthenticating)
                                  Interactive(
                                    style: InteractiveStyle.cta,
                                    onTap: retryPlatform
                                        ? _tryBiometric
                                        : _onBiometricPressed,
                                    semanticLabel: platformLabel,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Platform.isWindows || deviceFallback
                                              ? AppIcons.security
                                              : AppIcons.fingerprint,
                                        ),
                                        const SizedBox(width: AppSpacing.s),
                                        Flexible(
                                          child: Text(
                                            platformLabel,
                                            textAlign: TextAlign.center,
                                            style: AppTypography.controlLabel
                                                .copyWith(
                                                  color:
                                                      context.chroma.onAccent,
                                                ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
