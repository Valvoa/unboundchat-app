// SPDX-License-Identifier: MIT
import '../../../../core/config/backend_build_profile.dart';

// ignore_for_file: use_build_context_synchronously

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/password_strength_meter.dart';
import '../../../../shared/widgets/open_rail/kit/pill_segmented.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../data/providers/password_recovery_provider.dart'
    show PasswordResetRequestFailure, classifyPasswordResetRequestFailure;
import '../widgets/settings_scaffold.dart';
import '../widgets/settings_text_field.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

bool isValidAccountEmail(String email) {
  return RegExp(r'^[\w.+%-]+@([\w-]+\.)+[A-Za-z]{2,}$').hasMatch(email);
}

/// Projects stable authentication codes into reviewed, localized guidance.
/// Provider messages may contain private data and never belong on this surface.
String settingsAuthFailureMessage(
  AppLocalizations l10n,
  String? errorCode, {
  required String fallback,
}) => switch (errorCode) {
  AppErrorCode.syncAuthAccountExists => l10n.authAccountExists,
  AppErrorCode.syncAuthInvalidCredentials => l10n.authInvalidCredentials,
  AppErrorCode.authEmailNotConfirmed => l10n.emailNotConfirmed,
  AppErrorCode.syncAuthKeyringLocked ||
  AppErrorCode.syncAuthKeyringUnavailable => l10n.startupStorageUnavailableBody,
  AppErrorCode.syncAuthSecureStorageFailed => l10n.authSecureStorageFailed,
  AppErrorCode.syncAuthLaunchFailed ||
  AppErrorCode.syncGoogleUiUnavailable => l10n.authBrowserUnavailable,
  AppErrorCode.syncAuthListenerFailed => l10n.authCallbackUnavailable,
  AppErrorCode.syncAuthCallbackRejected => l10n.authCallbackRejected,
  AppErrorCode.syncAuthExchangeFailed => l10n.authExchangeFailed,
  AppErrorCode.syncGoogleClientConfiguration ||
  AppErrorCode.syncGoogleProviderConfiguration => l10n.authGoogleConfiguration,
  AppErrorCode.syncGoogleUserMismatch => l10n.authGoogleAccountMismatch,
  AppErrorCode.syncGoogleProviderFailed ||
  AppErrorCode.syncGoogleMissingToken ||
  AppErrorCode.syncAuthProviderResponseInvalid ||
  AppErrorCode.syncAuthProviderRejected ||
  AppErrorCode.syncAuthSessionRejected => l10n.authProviderFailed,
  AppErrorCode.syncAuthNetworkUnavailable =>
    '${l10n.noInternetConnection}. ${l10n.startupTryAgain}',
  AppErrorCode.syncAuthServiceUnavailable => l10n.authServiceUnavailable,
  AppErrorCode.syncAuthProfileUnavailable ||
  AppErrorCode.syncAuthProfilePermissionDenied => l10n.authProfileUnavailable,
  AppErrorCode.syncAuthStateInvalid ||
  AppErrorCode.syncAuthUnexpectedException ||
  AppErrorCode.syncAuthPartitionUnavailable ||
  AppErrorCode.syncAuthCleanupPending => l10n.authLocalStateUnavailable,
  AppErrorCode.syncAuthWeakPassword => l10n.authWeakPassword,
  AppErrorCode.syncAuthInProgress => l10n.authInProgress,
  AppErrorCode.syncAuthRateLimited => l10n.byocRateLimited,
  AppErrorCode.syncAuthCallbackTimedOut => l10n.authGoogleSignInExpired,
  AppErrorCode.syncAuthLaunchTimedOut ||
  AppErrorCode.syncAuthOutcomeUnknown => l10n.hermesProblemTimedOut,
  AppErrorCode.syncAuthCancelled ||
  AppErrorCode.syncGoogleInterrupted => l10n.googleConnectorAuthCancelled,
  _ => fallback,
};

/// Watches for a completed wipe sign-out during one Guest Cloud Sync sign-in.
final class StoppedAccountSignInAttempt {
  StoppedAccountSignInAttempt._(WidgetRef ref, this._canReturn) {
    // The row may already be visible before sign-in. Only a new notification
    // can authorize returning to it for this attempt.
    _subscription = ref.listenManual(syncStoppedAccountFlagProvider, (_, flag) {
      _recordedWipe = flag == SyncStoppedAccountFlag.oldBuildWipe;
    });
  }

  static StoppedAccountSignInAttempt? start(
    WidgetRef ref,
    bool Function()? canReturn,
  ) {
    if (canReturn == null || !canReturn()) return null;
    return StoppedAccountSignInAttempt._(ref, canReturn);
  }

  final bool Function() _canReturn;
  late final ProviderSubscription<SyncStoppedAccountFlag?> _subscription;
  bool _recordedWipe = false;

  bool returnIfStopped(
    BuildContext context,
    String? errorCode, {
    VoidCallback? beforePop,
  }) {
    if (!_recordedWipe ||
        errorCode != AppErrorCode.syncAuthSessionRejected ||
        !_canReturn() ||
        ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    // Close without resuming Cloud Sync setup as an authenticated user.
    beforePop?.call();
    Navigator.of(context).pop(false);
    return true;
  }

  void close() => _subscription.close();
}

class EmailAuthScreen extends ConsumerStatefulWidget {
  const EmailAuthScreen({
    super.key,
    this.initiallySignUp = false,
    this.canReturnToStoppedAccount,
  });

  final bool initiallySignUp;
  final bool Function()? canReturnToStoppedAccount;

  @override
  ConsumerState<EmailAuthScreen> createState() => _EmailAuthScreenState();
}

class _EmailAuthScreenState extends ConsumerState<EmailAuthScreen> {
  final _formKey = GlobalKey<FormState>();
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  final _confirmPasswordController = TextEditingController();

  bool _isLoading = false;
  late bool _isSignUp;
  bool _obscurePassword = true;
  bool _obscureConfirmPassword = true;
  String? _error;

  /// Set when signup succeeded but the server withheld the session: the
  /// account exists and the emailed link has to be followed before it can be
  /// used, so the form is replaced by a "check your inbox" state. True when
  /// the server's reply also hides whether the address was already
  /// registered.
  bool? _pendingConfirmationHidesAccount;
  String? _pendingConfirmationEmail;

  @override
  void initState() {
    super.initState();
    _isSignUp = widget.initiallySignUp;
    _passwordController.addListener(_refreshStrength);
    _confirmPasswordController.addListener(_refreshStrength);
  }

  void _refreshStrength() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    _confirmPasswordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    if (!BackendBuildProfile.selected.isConfigured) {
      return SettingsScaffold(
        title: _isSignUp ? l10n.createAccount : l10n.signIn,
        child: Center(
          child: Semantics(liveRegion: true, child: Text(l10n.notConfigured)),
        ),
      );
    }

    final hidesAccount = _pendingConfirmationHidesAccount;
    if (hidesAccount != null) {
      return SettingsScaffold(
        title: l10n.confirmEmailTitle,
        child: _ConfirmEmailPanel(
          hidesAccountExistence: hidesAccount,
          email: _pendingConfirmationEmail,
          onBackToSignIn: _returnToSignIn,
        ),
      );
    }

    return SettingsScaffold(
      title: _isSignUp ? l10n.createAccount : l10n.signIn,
      child: SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.xl,
            AppSpacing.l,
            24 + MediaQuery.of(context).padding.bottom,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Opacity(
                opacity: _isLoading ? .5 : 1,
                child: IgnorePointer(
                  ignoring: _isLoading,
                  child: PillSegmented<bool>(
                    segments: [
                      PillSegment(value: false, label: l10n.signIn),
                      PillSegment(value: true, label: l10n.createAccount),
                    ],
                    value: _isSignUp,
                    onChanged: (value) => setState(() {
                      _isSignUp = value;
                      _error = null;
                      _confirmPasswordController.clear();
                    }),
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.l),
              if (_error != null) ...[
                _ErrorCard(
                  message: _error!,
                  onDismiss: () => setState(() => _error = null),
                ),
                const SizedBox(height: AppSpacing.l),
              ],
              Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SectionHeader(label: l10n.email),
                    SettingsTextField(
                      controller: _emailController,
                      hintText: 'you@example.com',
                      prefixIcon: AppIcons.emailOutlined,
                      keyboardType: TextInputType.emailAddress,
                      textInputAction: TextInputAction.next,
                      enabled: !_isLoading,
                      validator: (value) {
                        if (value == null || value.trim().isEmpty) {
                          return l10n.emailRequired;
                        }
                        if (!isValidAccountEmail(value.trim())) {
                          return l10n.invalidEmail;
                        }
                        return null;
                      },
                    ),
                    SectionHeader(label: l10n.password),
                    SettingsTextField(
                      controller: _passwordController,
                      hintText: '••••••••',
                      prefixIcon: AppIcons.lockOutline,
                      secretInput: true,
                      obscureText: _obscurePassword,
                      textInputAction: _isSignUp
                          ? TextInputAction.next
                          : TextInputAction.done,
                      enabled: !_isLoading,
                      onSubmitted: _isSignUp ? null : (_) => _handleSubmit(),
                      suffix: Interactive(
                        style: InteractiveStyle.icon,
                        onTap: () => setState(
                          () => _obscurePassword = !_obscurePassword,
                        ),
                        semanticLabel: _obscurePassword
                            ? l10n.showPassword
                            : l10n.hidePassword,
                        child: Icon(
                          _obscurePassword
                              ? AppIcons.visibilityOutlined
                              : AppIcons.visibilityOffOutlined,
                          size: 18,
                        ),
                      ),
                      validator: (value) {
                        if (value == null || value.isEmpty) {
                          return l10n.passwordRequired;
                        }
                        if (_isSignUp && value.length < 8) {
                          return l10n.passwordTooShort;
                        }
                        return null;
                      },
                    ),
                    if (_isSignUp) ...[
                      const SizedBox(height: AppSpacing.s),
                      PasswordStrengthMeter(
                        criteriaMet: passwordStrengthCriteriaMet(
                          _passwordController.text,
                        ),
                        semanticLabel: l10n.password,
                      ),
                      SectionHeader(label: l10n.confirmPassword),
                      SettingsTextField(
                        controller: _confirmPasswordController,
                        stateBorderColor:
                            _confirmPasswordController.text.isEmpty
                            ? null
                            : _confirmPasswordController.text ==
                                  _passwordController.text
                            ? context.chroma.success
                            : context.chroma.danger,
                        hintText: '••••••••',
                        prefixIcon: AppIcons.lockOutline,
                        secretInput: true,
                        obscureText: _obscureConfirmPassword,
                        textInputAction: TextInputAction.done,
                        enabled: !_isLoading,
                        onSubmitted: (_) => _handleSubmit(),
                        suffix: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_confirmPasswordController.text.isNotEmpty &&
                                _confirmPasswordController.text ==
                                    _passwordController.text)
                              Icon(
                                AppIcons.check,
                                size: 18,
                                color: context.chroma.success,
                              ),
                            Interactive(
                              style: InteractiveStyle.icon,
                              onTap: () => setState(
                                () => _obscureConfirmPassword =
                                    !_obscureConfirmPassword,
                              ),
                              semanticLabel: _obscureConfirmPassword
                                  ? l10n.showPassword
                                  : l10n.hidePassword,
                              child: Icon(
                                _obscureConfirmPassword
                                    ? AppIcons.visibilityOutlined
                                    : AppIcons.visibilityOffOutlined,
                                size: 18,
                              ),
                            ),
                          ],
                        ),
                        validator: (value) {
                          if (value != _passwordController.text) {
                            return l10n.passwordsDoNotMatch;
                          }
                          return null;
                        },
                      ),
                      if (_confirmPasswordController.text.isNotEmpty &&
                          _confirmPasswordController.text !=
                              _passwordController.text)
                        Padding(
                          padding: const EdgeInsets.only(top: AppSpacing.s),
                          child: Text(
                            l10n.passwordsDoNotMatch,
                            style: AppTypography.supporting.copyWith(
                              color: context.chroma.danger,
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
              if (!_isSignUp) ...[
                const SizedBox(height: AppSpacing.s),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Interactive(
                    style: InteractiveStyle.action,
                    onTap: _isLoading ? null : _handleForgotPassword,
                    semanticLabel: l10n.forgotPassword,
                    child: Text(
                      l10n.forgotPassword,
                      style: const TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: AppSpacing.xl),
              SizedBox(
                width: double.infinity,
                child: CtaButton(
                  label: _isSignUp ? l10n.createAccount : l10n.signIn,
                  busy: _isLoading,
                  onPressed: _isLoading ? null : _handleSubmit,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _handleSubmit() async {
    if (!_formKey.currentState!.validate()) return;
    final l10n = AppLocalizations.of(context)!;

    setState(() {
      _isLoading = true;
      _error = null;
    });

    final stopwatch = Stopwatch()..start();
    final attempt = _isSignUp
        ? null
        : StoppedAccountSignInAttempt.start(
            ref,
            widget.canReturnToStoppedAccount,
          );
    try {
      final authService = ref.read(syncAuthProvider);
      final email = _emailController.text.trim();
      final password = _passwordController.text;

      final result = _isSignUp
          ? await authService.signUpWithEmail(email: email, password: password)
          : await authService.signInWithEmail(email: email, password: password);

      if (!mounted) return;

      if (result.success) {
        if (_isSignUp) {
          final queueManager = ref.read(syncQueueManagerProvider);
          await queueManager.clearQueue();
          await queueManager.clearAllSyncIds();
        }
        Navigator.of(context).pop(true);
      } else if (result.requiresEmailConfirmation) {
        // The account exists but the server requires confirmation first.
        // Not an authentication failure — no error surface, no retry.
        setState(() {
          _pendingConfirmationHidesAccount =
              result.confirmationHidesAccountExistence;
          _pendingConfirmationEmail = result.pendingConfirmationEmail ?? email;
        });
      } else {
        AppLogger.instance.event(
          switch (result.errorCode) {
            AppErrorCode.syncAuthLaunchTimedOut ||
            AppErrorCode.syncAuthCallbackTimedOut ||
            AppErrorCode.syncAuthOutcomeUnknown =>
              LogEvents.authEmailAuthenticationTimedOut,
            AppErrorCode.syncAuthCancelled ||
            AppErrorCode.syncGoogleInterrupted =>
              LogEvents.authEmailAuthenticationCancelled,
            AppErrorCode.syncAuthNetworkUnavailable ||
            AppErrorCode.syncAuthServiceUnavailable =>
              LogEvents.authEmailAuthenticationDegraded,
            AppErrorCode.syncAuthAccountExists ||
            AppErrorCode.syncAuthInvalidCredentials ||
            AppErrorCode.syncAuthWeakPassword ||
            AppErrorCode.syncAuthRateLimited ||
            AppErrorCode.syncAuthInProgress ||
            AppErrorCode.syncAuthSessionRejected =>
              LogEvents.authEmailAuthenticationBlocked,
            _ => LogEvents.authEmailAuthenticationFailed,
          },
          fields: authFailureFields(
            result,
            errorCode: result.errorCode,
            elapsed: stopwatch.elapsed,
          ),
        );
        if (attempt?.returnIfStopped(context, result.errorCode) == true) {
          return;
        }
        setState(() {
          _error = settingsAuthFailureMessage(
            l10n,
            result.errorCode,
            fallback: l10n.authenticationFailed,
          );
        });
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.authEmailAuthenticationFailed,
        fields: authFailureFields(error, elapsed: stopwatch.elapsed),
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        setState(() {
          _error = settingsAuthFailureMessage(
            l10n,
            error is LoggableError ? error.errorCode : null,
            fallback: l10n.authenticationFailed,
          );
        });
      }
    } finally {
      attempt?.close();
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  void _returnToSignIn() {
    setState(() {
      _pendingConfirmationHidesAccount = null;
      _pendingConfirmationEmail = null;
      _isSignUp = false;
      _error = null;
      _passwordController.clear();
      _confirmPasswordController.clear();
    });
  }

  Future<void> _handleForgotPassword() async {
    final l10n = AppLocalizations.of(context)!;
    final email = _emailController.text.trim();

    if (email.isEmpty || !isValidAccountEmail(email)) {
      setState(() {
        _error = l10n.enterEmailForReset;
      });
      return;
    }

    setState(() {
      _isLoading = true;
      _error = null;
    });

    try {
      final authService = ref.read(syncAuthProvider);
      final sent = await authService.sendPasswordResetEmail(email);

      if (!mounted) return;

      if (sent) {
        AppFeedback.success(context, l10n.passwordResetSent);
      } else {
        setState(() {
          _error = l10n.passwordResetFailed;
        });
      }
    } catch (error) {
      final failure = classifyPasswordResetRequestFailure(error);
      AppLogger.instance.event(
        switch (failure) {
          PasswordResetRequestFailure.outcomeUnknown =>
            LogEvents.syncAuthenticationTimedOut,
          PasswordResetRequestFailure.network ||
          PasswordResetRequestFailure.rateLimited =>
            LogEvents.syncAuthenticationBlocked,
          PasswordResetRequestFailure.failed =>
            LogEvents.syncPasswordResetFailed,
        },
        fields: {
          'flow': LogValue.token('password_reset'),
          'stage': LogValue.token('request_feedback'),
          'reason': LogValue.name(failure),
        },
      );
      if (mounted) {
        setState(() {
          _error = switch (failure) {
            PasswordResetRequestFailure.network => l10n.noInternetConnection,
            PasswordResetRequestFailure.rateLimited =>
              l10n.agentFailureRateLimitedNotice,
            PasswordResetRequestFailure.outcomeUnknown =>
              l10n.hermesProblemTimedOut,
            PasswordResetRequestFailure.failed => l10n.passwordResetFailed,
          };
        });
      }
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }
}

/// "Check your inbox" state shown after a signup the server left pending.
///
/// [hidesAccountExistence] gets deliberately hedged copy: Supabase hides
/// whether the address was already registered, and so must this screen.
class _ConfirmEmailPanel extends StatelessWidget {
  const _ConfirmEmailPanel({
    required this.hidesAccountExistence,
    required this.email,
    required this.onBackToSignIn,
  });

  final bool hidesAccountExistence;
  final String? email;
  final VoidCallback onBackToSignIn;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final address = email;

    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          AppSpacing.l,
          AppSpacing.xl,
          AppSpacing.l,
          24 + MediaQuery.of(context).padding.bottom,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: context.chroma.accentContainer,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: context.chroma.accentBorder,
                    width: 1,
                  ),
                ),
                alignment: Alignment.center,
                child: Icon(
                  AppIcons.emailOutlined,
                  size: 28,
                  color: context.chroma.accent,
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            Text(
              l10n.confirmEmailTitle,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 20,
                fontWeight: FontWeight.w600,
                color: context.chroma.textPrimary,
                letterSpacing: -0.4,
                height: 1.3,
              ),
            ),
            if (address != null) ...[
              const SizedBox(height: AppSpacing.s),
              Text(
                address,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: context.chroma.textPrimary,
                  height: 1.4,
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.s),
            Text(
              hidesAccountExistence
                  ? l10n.confirmEmailMaybeRegistered
                  : l10n.confirmEmailDescription,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13.5,
                color: context.chroma.textTertiary,
                height: 1.5,
              ),
            ),
            const SizedBox(height: AppSpacing.xl),
            SizedBox(
              width: double.infinity,
              child: Interactive(
                style: InteractiveStyle.cta,
                onTap: onBackToSignIn,
                semanticLabel: l10n.backToSignIn,
                child: Text(
                  l10n.backToSignIn,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                    letterSpacing: -0.14,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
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
