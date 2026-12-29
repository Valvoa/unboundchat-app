// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/backend_build_profile.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/apple_sign_in_button.dart';
import '../../../../shared/widgets/google_sign_in_button.dart';
import '../../../../shared/providers/google_auth_capabilities_provider.dart';
import '../../../../shared/providers/pending_identity_action.dart';
import '../../../../shared/widgets/open_rail/kit/option_card.dart';
import '../../data/providers/auth_browser_fallback_controller.dart';
import '../../data/providers/settings_sync_controller.dart';
import '../widgets/auth_browser_fallback_panel.dart';
import '../widgets/settings_scaffold.dart';
import 'anon_account_setup_screen.dart';
import 'email_auth_screen.dart';
import 'recovery_phrase_entry_screen.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Full-screen authentication method selection.
class AuthMethodScreen extends ConsumerStatefulWidget {
  const AuthMethodScreen({super.key});

  @override
  ConsumerState<AuthMethodScreen> createState() => _AuthMethodScreenState();
}

class _AuthMethodScreenState extends ConsumerState<AuthMethodScreen> {
  _AuthMethod? _authMethodInFlight;
  bool _hasSucceeded = false;
  String? _error;
  final _googleFocus = FocusNode(debugLabel: 'Google sign-in row');
  AuthBrowserFallbackController? _browserController;
  SettingsBrowserFallbackAction? _browserFallback;
  bool _browserOpening = false;

  /// Only the owned loopback flow acknowledges its browser launch; from then
  /// until a callback is selected, the wait can be cancelled.
  bool _browserOpened = false;
  bool _browserFinishing = false;
  bool _browserExpired = false;
  bool _routeExiting = false;
  bool _browserCancelRequested = false;
  bool _closeAfterBrowserCancel = false;

  bool get _canCancelBrowser =>
      (_browserFallback != null || _browserOpened) &&
      !_browserFinishing &&
      !_routeExiting;

  bool get _isAnyAuthInProgress => _authMethodInFlight != null;

  bool _canReturnToStoppedAccount() =>
      mounted &&
      ref.read(syncIdentityResetOfferedProvider) &&
      ref.read(pendingIdentityActionProvider)?.kind ==
          PendingIdentityActionKind.enableSync;

  // Apple's HIG requires Sign in with Apple to be at least as prominent
  // as other third-party login options. Showing it on Apple platforms
  // (and macOS for parity) keeps the auth screen HIG-compliant.
  bool get _showAppleButton {
    if (kIsWeb) return false;
    return defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS;
  }

  @override
  void dispose() {
    _browserController?.cancel();
    _googleFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<Object?>(
      canPop: !_browserFinishing,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) return;
        _routeExiting = true;
        if (!_hasSucceeded) _browserController?.cancel();
      },
      child: CallbackShortcuts(
        bindings: {
          if (_canCancelBrowser)
            const SingleActivator(LogicalKeyboardKey.escape): _cancelBrowser
          else if (_browserExpired && !_isAnyAuthInProgress)
            const SingleActivator(LogicalKeyboardKey.escape): () =>
                Navigator.of(context).pop(),
        },
        child: _buildScreen(context),
      ),
    );
  }

  Widget _buildScreen(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return SettingsScaffold(
      title: l10n.signInToSync,
      leading: IconButton(
        tooltip: l10n.close,
        icon: const Icon(AppIcons.close),
        onPressed: _canCancelBrowser
            ? () => _cancelBrowser(close: true)
            : _isAnyAuthInProgress
            ? null
            : () => Navigator.of(context).pop(),
      ),
      child: !BackendBuildProfile.selected.isConfigured
          ? Center(
              child: Semantics(
                liveRegion: true,
                child: Text(l10n.notConfigured),
              ),
            )
          : SafeArea(
              child: SingleChildScrollView(
                padding: EdgeInsetsDirectional.fromSTEB(
                  AppSpacing.l,
                  AppSpacing.xl,
                  AppSpacing.l,
                  24 + MediaQuery.of(context).padding.bottom,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const _Header(),
                    const SizedBox(height: AppSpacing.xl),
                    if (_browserFallback case final fallback?) ...[
                      AuthBrowserFallbackPanel(
                        unconfirmed: fallback.unconfirmed,
                        finishing: _browserFinishing,
                        onCopy: fallback.copyPendingSignInLink,
                        onCancel: _cancelBrowser,
                      ),
                      const SizedBox(height: AppSpacing.l),
                    ] else if (_error != null) ...[
                      _ErrorCard(
                        message: _error!,
                        onDismiss: () => setState(() => _error = null),
                      ),
                      const SizedBox(height: AppSpacing.l),
                    ],
                    SectionHeader(label: l10n.connectYourAccount),
                    Container(
                      decoration: BoxDecoration(
                        color: context.chroma.surface,
                        borderRadius: AppRadius.rM,
                        border: Border.all(color: context.chroma.borderSubtle),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        children: [
                          if (_showAppleButton) ...[
                            AppleSignInButton(
                              label: l10n.continueWithApple,
                              subtitle: l10n.signInWithAppleSubtitle,
                              isLoading:
                                  _authMethodInFlight == _AuthMethod.apple,
                              onPressed: _isAnyAuthInProgress
                                  ? null
                                  : _handleAppleSignIn,
                            ),
                            Divider(
                              height: 1,
                              color: context.chroma.borderSubtle,
                            ),
                          ],
                          if (ref.watch(googleSyncSignInAvailableProvider))
                            _buildGoogleButton(l10n),
                          if (!ref.watch(googleSyncSignInAvailableProvider))
                            Padding(
                              padding: const EdgeInsets.all(AppSpacing.m),
                              child: Text(l10n.googleConnectorAuthUnavailable),
                            ),
                          Divider(
                            height: 1,
                            color: context.chroma.borderSubtle,
                          ),
                          _AuthOptionCard(
                            icon: AppIcons.emailOutlined,
                            title: l10n.useEmail,
                            subtitle: l10n.signInOrCreateWithEmail,
                            onTap: _isAnyAuthInProgress
                                ? null
                                : () => _openEmailAuth(context),
                          ),
                          Divider(
                            height: 1,
                            color: context.chroma.borderSubtle,
                          ),
                          _AuthOptionCard(
                            icon: AppIcons.shieldOutlined,
                            title: l10n.anonymousAccount,
                            subtitle: l10n.noEmailRequiredPrivacy,
                            badge: l10n.anonymousAccountPrivateBadge,
                            onTap: _isAnyAuthInProgress
                                ? null
                                : () => _openAnonymousOptions(context),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
    );
  }

  Widget _buildGoogleButton(AppLocalizations l10n) => Focus(
    focusNode: _googleFocus,
    canRequestFocus: false,
    includeSemantics: false,
    child: Semantics(
      liveRegion: _browserOpening,
      label: _browserOpening ? l10n.authBrowserOpening : null,
      child: GoogleSignInButton(
        style: GoogleSignInStyle.card,
        label: l10n.continueWithGoogle,
        subtitle: l10n.quickAndEasySignIn,
        isLoading: _authMethodInFlight == _AuthMethod.google,
        onPressed: _isAnyAuthInProgress ? null : _handleGoogleSignIn,
      ),
    ),
  );

  void _cancelBrowser({bool close = false}) {
    if (!_canCancelBrowser) return;
    _browserCancelRequested = true;
    _closeAfterBrowserCancel |= close;
    _browserController?.cancel();
  }

  void _markBrowserOpened() {
    _browserOpening = false;
    _browserOpened = true;
  }

  void _finishGoogleSignIn({String? expiry}) {
    _browserController = null;
    if (!mounted || _routeExiting || _hasSucceeded) return;
    setState(() {
      _authMethodInFlight = null;
      _browserFallback = null;
      _browserOpening = false;
      _browserOpened = false;
      _browserFinishing = false;
      if (expiry != null) {
        _error = expiry;
        _browserExpired = true;
      }
    });
    if (_closeAfterBrowserCancel) {
      Navigator.of(context).pop();
    } else if (_browserCancelRequested || expiry != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _routeExiting || _isAnyAuthInProgress) return;
        for (final control in _googleFocus.descendants) {
          if (control.canRequestFocus) {
            control.requestFocus();
            break;
          }
        }
      });
    }
  }

  void _completeGoogleSignIn() {
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    final navigator = Navigator.of(context);
    _hasSucceeded = true;
    if (route.isCurrent) {
      navigator.pop(true);
    } else {
      // A late exchange can settle while another route covers this screen.
      navigator.removeRoute(route, true);
    }
  }

  Future<void> _handleGoogleSignIn() async {
    const method = _AuthMethod.google;
    if (_isAnyAuthInProgress || _hasSucceeded) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _authMethodInFlight = method;
      _error = null;
      _browserExpired = false;
      _browserCancelRequested = false;
      _closeAfterBrowserCancel = false;
      _browserOpening =
          !kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.linux ||
              defaultTargetPlatform == TargetPlatform.windows);
    });

    final stopwatch = Stopwatch()..start();
    late final AuthBrowserFallbackController browserController;
    bool isCurrent() =>
        mounted &&
        !_routeExiting &&
        identical(_browserController, browserController);
    _browserController = browserController = AuthBrowserFallbackController(
      onFallback: (action) {
        if (!isCurrent() || _browserCancelRequested) return;
        setState(() {
          _browserOpening = false;
          _browserFallback = action;
        });
      },
      onBrowserOpened: () {
        if (isCurrent()) setState(_markBrowserOpened);
      },
      onCallbackSelected: () {
        if (!isCurrent()) return;
        setState(() {
          _browserOpening = false;
          _browserFinishing = true;
        });
      },
      onCallbackDeadline: () {
        if (!isCurrent() || !_browserFinishing) return;
        AppLogger.instance.event(
          LogEvents.authGoogleSignInTimedOut,
          fields: authFailureFields(
            TimeoutException('Google sign-in callback deadline'),
            errorCode: AppErrorCode.syncAuthCallbackTimedOut,
            elapsed: stopwatch.elapsed,
          ),
        );
        _finishGoogleSignIn(expiry: l10n.authGoogleSignInExpired);
      },
    );
    final attempt = StoppedAccountSignInAttempt.start(
      ref,
      _canReturnToStoppedAccount,
    );
    try {
      final result = await browserController.signIn(
        ref.read(settingsSyncControllerProvider),
      );

      // The flow can outlive this screen (closed, or replaced by the flow's
      // own partition cutover); its refusal must still reach the log.
      if (!result.success) {
        AppLogger.instance.event(
          switch (result.errorCode) {
            AppErrorCode.syncAuthLaunchTimedOut ||
            AppErrorCode.syncAuthCallbackTimedOut ||
            AppErrorCode.syncAuthOutcomeUnknown =>
              LogEvents.authGoogleSignInTimedOut,
            AppErrorCode.syncAuthCancelled ||
            AppErrorCode.syncGoogleInterrupted =>
              LogEvents.authGoogleSignInCancelled,
            AppErrorCode.syncAuthNetworkUnavailable ||
            AppErrorCode.syncAuthServiceUnavailable =>
              LogEvents.authGoogleSignInDegraded,
            AppErrorCode.syncGoogleUiUnavailable ||
            AppErrorCode.syncGoogleUserMismatch ||
            AppErrorCode.syncAuthInProgress ||
            AppErrorCode.syncAuthInvalidCredentials ||
            AppErrorCode.syncAuthRateLimited ||
            AppErrorCode.syncAuthSessionRejected =>
              LogEvents.authGoogleSignInBlocked,
            _ => LogEvents.authGoogleSignInFailed,
          },
          fields: authFailureFields(
            result,
            errorCode: result.errorCode,
            elapsed: stopwatch.elapsed,
          ),
        );
      }
      if (!mounted || _routeExiting || _hasSucceeded) {
        return;
      }

      if (result.success) {
        _completeGoogleSignIn();
      } else if (isCurrent() && !_browserCancelRequested) {
        if (attempt?.returnIfStopped(context, result.errorCode) == true) {
          return;
        }
        setState(() {
          _error = _googleFailureMessage(l10n, result.errorCode);
        });
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.authGoogleSignInFailed,
        fields: authFailureFields(error, elapsed: stopwatch.elapsed),
        error: error,
        stackTrace: stackTrace,
      );
      if (isCurrent() && !_browserCancelRequested) {
        setState(() {
          _error = _googleFailureMessage(
            l10n,
            error is LoggableError ? error.errorCode : null,
          );
        });
      }
    } finally {
      attempt?.close();
      if (identical(_browserController, browserController)) {
        _finishGoogleSignIn();
      }
    }
  }

  String _googleFailureMessage(AppLocalizations l10n, String? code) =>
      switch (code) {
        AppErrorCode.syncAuthLaunchTimedOut ||
        AppErrorCode.syncAuthOutcomeUnknown => l10n.authGoogleSignInExpired,
        _ => settingsAuthFailureMessage(
          l10n,
          code,
          fallback: l10n.signInFailed,
        ),
      };

  Future<void> _handleAppleSignIn() async {
    const method = _AuthMethod.apple;
    if (_isAnyAuthInProgress || _hasSucceeded) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _authMethodInFlight = method;
      _error = null;
    });

    final stopwatch = Stopwatch()..start();
    try {
      final result = await ref
          .read(settingsSyncControllerProvider)
          .signInWithApple();

      if (!mounted || _authMethodInFlight != method || _hasSucceeded) {
        return;
      }

      if (result.success) {
        _hasSucceeded = true;
        Navigator.of(context).pop(true);
      } else if (result.error != null && result.error != 'Sign in cancelled') {
        AppLogger.instance.event(
          LogEvents.authAppleSignInFailed,
          fields: authFailureFields(
            result,
            errorCode: result.errorCode,
            elapsed: stopwatch.elapsed,
          ),
        );
        setState(() {
          _error = settingsAuthFailureMessage(
            l10n,
            result.errorCode,
            fallback: l10n.signInFailed,
          );
        });
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.authAppleSignInFailed,
        fields: authFailureFields(error, elapsed: stopwatch.elapsed),
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        setState(() {
          _error = settingsAuthFailureMessage(
            l10n,
            error is LoggableError ? error.errorCode : null,
            fallback: l10n.signInFailed,
          );
        });
      }
    } finally {
      if (mounted && _authMethodInFlight == method && !_hasSucceeded) {
        setState(() => _authMethodInFlight = null);
      }
    }
  }

  Future<void> _openEmailAuth(BuildContext context) async {
    const method = _AuthMethod.email;
    if (_isAnyAuthInProgress || _hasSucceeded) return;
    setState(() {
      _authMethodInFlight = method;
      _error = null;
    });
    final navigator = Navigator.of(context);
    try {
      final result = await navigator.push<bool>(
        platformPageRoute(
          builder: (_) => EmailAuthScreen(
            canReturnToStoppedAccount: _canReturnToStoppedAccount,
          ),
        ),
      );

      _completeChildSignIn(navigator, method, result);
    } finally {
      if (mounted && _authMethodInFlight == method && !_hasSucceeded) {
        setState(() => _authMethodInFlight = null);
      }
    }
  }

  void _completeChildSignIn(
    NavigatorState navigator,
    _AuthMethod method,
    bool? result,
  ) {
    if (!mounted || _authMethodInFlight != method || _hasSucceeded) return;
    if (result == true) {
      _hasSucceeded = true;
      navigator.pop(true);
    } else if (result == false && ModalRoute.of(context)?.isCurrent == true) {
      // The form observed a completed wipe sign-out.
      navigator.pop(false);
    }
  }

  Future<void> _openAnonymousOptions(BuildContext context) async {
    const method = _AuthMethod.anonymous;
    if (_isAnyAuthInProgress || _hasSucceeded) return;
    setState(() {
      _authMethodInFlight = method;
      _error = null;
    });
    final navigator = Navigator.of(context);
    try {
      final result = await showAppSheet<String>(
        context: context,
        showGrabHandle: false,
        builder: (_) => const _AnonymousOptionsSheet(),
      );

      if (!mounted ||
          _authMethodInFlight != method ||
          _hasSucceeded ||
          result == null) {
        return;
      }

      if (result == 'create') {
        final success = await navigator.push<bool>(
          platformPageRoute(builder: (_) => const AnonAccountSetupScreen()),
        );
        if (success == true &&
            mounted &&
            _authMethodInFlight == method &&
            !_hasSucceeded) {
          _hasSucceeded = true;
          navigator.pop(true);
        }
      } else if (result == 'recover') {
        final recovery = await navigator.push<bool>(
          platformPageRoute(
            builder: (_) => RecoveryPhraseEntryScreen(
              canReturnToStoppedAccount: _canReturnToStoppedAccount,
            ),
          ),
        );
        _completeChildSignIn(navigator, method, recovery);
      }
    } finally {
      if (mounted && _authMethodInFlight == method && !_hasSucceeded) {
        setState(() => _authMethodInFlight = null);
      }
    }
  }
}

enum _AuthMethod { google, apple, email, anonymous }

class _Header extends StatelessWidget {
  const _Header();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.syncDataAcrossDevices,
          style: AppTypography.displaySerif.copyWith(
            color: context.chroma.textPrimary,
          ),
        ),
        const SizedBox(height: 10),
        Text(
          l10n.authDataSharingNotice,
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textTertiary,
          ),
        ),
      ],
    );
  }
}

class _ErrorCard extends StatelessWidget {
  final String message;
  final VoidCallback onDismiss;

  const _ErrorCard({required this.message, required this.onDismiss});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.dangerContainer,
        borderRadius: AppRadius.rM,
        border: Border.all(
          color: context.chroma.danger.withValues(alpha: 0.45),
          width: 1,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(AppIcons.errorOutline, color: context.chroma.danger, size: 18),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                color: context.chroma.textPrimary,
                height: 1.4,
              ),
            ),
          ),
          Interactive(
            style: InteractiveStyle.icon,
            onTap: onDismiss,
            semanticLabel: AppLocalizations.of(context)!.dismiss,
            child: const Icon(AppIcons.close, size: 16),
          ),
        ],
      ),
    );
  }
}

class _AuthOptionCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final String? badge;
  final VoidCallback? onTap;

  const _AuthOptionCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    this.badge,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.settingsRow,
      onTap: onTap,
      semanticLabel: title,
      child: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: context.chroma.surfaceRaised,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: context.chroma.borderSubtle),
            ),
            alignment: Alignment.center,
            child: Icon(icon, size: 16, color: context.chroma.textSecondary),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        style: AppTypography.settingsTitle.copyWith(
                          color: context.chroma.textPrimary,
                        ),
                      ),
                    ),
                    if (badge != null) ...[
                      const SizedBox(width: AppSpacing.s),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: context.chroma.successContainer,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          badge!,
                          style: TextStyle(
                            fontFamily: 'JetBrainsMono',
                            fontSize: 10,
                            fontWeight: FontWeight.w500,
                            color: context.chroma.success,
                            letterSpacing: 0.4,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          Transform.flip(
            flipX: Directionality.of(context) == TextDirection.rtl,
            child: Icon(
              AppIcons.chevronRight,
              size: 14,
              color: context.chroma.textDisabled,
            ),
          ),
        ],
      ),
    );
  }
}

class _AnonymousOptionsSheet extends StatelessWidget {
  const _AnonymousOptionsSheet();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        AppSpacing.l,
        AppSpacing.l,
        AppSpacing.l,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: context.chroma.textDisabled,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.xl),
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: context.chroma.accentContainer,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: context.chroma.accentBorder,
                    width: 1,
                  ),
                ),
                alignment: Alignment.center,
                child: Icon(
                  AppIcons.shieldOutlined,
                  size: 20,
                  color: context.chroma.accent,
                ),
              ),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      l10n.anonymousAccount,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: context.chroma.textPrimary,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      l10n.completePrivacyWithRecovery,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12.5,
                        color: context.chroma.textTertiary,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.l),
          OptionCard(
            icon: AppIcons.add,
            title: l10n.createNewAccount,
            description: l10n.generateRecoveryPhrase,
            onTap: () => Navigator.of(context).pop('create'),
          ),
          const SizedBox(height: AppSpacing.s),
          OptionCard(
            icon: AppIcons.restore,
            title: l10n.recoverExistingAccount,
            description: l10n.enterYour12WordPhrase,
            onTap: () => Navigator.of(context).pop('recover'),
          ),
          const SizedBox(height: AppSpacing.l),
          Container(
            padding: const EdgeInsets.all(AppSpacing.m),
            decoration: BoxDecoration(
              color: context.chroma.surface,
              borderRadius: AppRadius.rS,
              border: Border.all(color: context.chroma.borderSubtle, width: 1),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  AppIcons.infoOutline,
                  size: 14,
                  color: context.chroma.textTertiary,
                ),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Text(
                    l10n.recoveryPhraseOnlyWay,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 12,
                      color: context.chroma.textTertiary,
                      height: 1.5,
                    ),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(
            height: MediaQuery.of(context).padding.bottom + AppSpacing.s,
          ),
        ],
      ),
    );
  }
}
