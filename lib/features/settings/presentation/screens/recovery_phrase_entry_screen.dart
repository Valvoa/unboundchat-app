// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../shared/providers/pending_identity_action.dart';
import '../../../../shared/widgets/open_rail/kit/pixel_meter.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/pending_identity_action_resumer.dart';
import '../../../../services/anon_auth/anon_auth_providers.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/sync/sync_providers.dart';
import '../widgets/recovery_phrase_input.dart';
import '../widgets/settings_scaffold.dart';
import 'email_auth_screen.dart' show StoppedAccountSignInAttempt;
import 'package:unboundchat/core/config/app_chroma.dart';

class RecoveryPhraseEntryScreen extends ConsumerStatefulWidget {
  const RecoveryPhraseEntryScreen({super.key, this.canReturnToStoppedAccount});

  final bool Function()? canReturnToStoppedAccount;

  @override
  ConsumerState<RecoveryPhraseEntryScreen> createState() =>
      _RecoveryPhraseEntryScreenState();
}

class _RecoveryPhraseEntryScreenState
    extends ConsumerState<RecoveryPhraseEntryScreen> {
  bool _isRecovering = false;
  bool _clearedAfterWipe = false;
  String? _error;

  late final AnonAccountRecoveryNotifier _recoveryNotifier;

  @override
  void initState() {
    super.initState();
    _recoveryNotifier = ref.read(anonAccountRecoveryProvider.notifier);
  }

  @override
  void dispose() {
    if (!_clearedAfterWipe) _recoveryNotifier.reset();
    super.dispose();
  }

  Future<void> _onRecover() async {
    final state = ref.read(anonAccountRecoveryProvider);
    if (!state.isValid) return;
    final l10n = AppLocalizations.of(context)!;
    final notifier = _recoveryNotifier;
    final authService = ref.read(syncAuthProvider);
    // `State.mounted` can stay true after `dispose` reset its provider.
    final route = context;
    final identity = ref.read(localDataIdentityProvider);
    final pendingActions = ref.read(pendingIdentityActionProvider.notifier);
    final clock = ref.read(pendingIdentityActionClockProvider);

    setState(() {
      _isRecovering = true;
      _error = null;
    });

    StoppedAccountSignInAttempt? attempt;
    PendingIdentityAction? handoff;
    try {
      final credentials = await notifier.getCredentials();
      if (!route.mounted) return;

      if (credentials == null) {
        throw Exception('Failed to derive credentials');
      }

      if (identity.isGuest) {
        // The partition switch disposes this screen before sign-in returns.
        handoff = pendingActions.stageRecoveryHandoff(
          email: credentials.email,
          password: credentials.password,
          salt: credentials.encryptionSalt,
          now: clock(),
        );
      } else {
        _reportOtherAccount(authService.currentUser?.email, credentials.email);
      }
      attempt = StoppedAccountSignInAttempt.start(
        ref,
        widget.canReturnToStoppedAccount,
      );
      final result = await authService.signInWithEmail(
        email: credentials.email,
        password: credentials.password,
      );
      if (!result.success && handoff != null && pendingActions.isMounted) {
        if (pendingActions.retainForStartFresh(handoff, result.errorCode)) {
          return;
        }
        pendingActions.undoRecoveryHandoff(handoff);
      }
      if (!route.mounted) return;

      if (!result.success) {
        if (result.error?.contains('Invalid login credentials') == true) {
          AppLogger.instance.event(LogEvents.authRecoveryPhraseAccountNotFound);
          setState(() {
            _isRecovering = false;
            _error = l10n.recoveryPhraseAccountNotFound;
          });
          return;
        }
        AppLogger.instance.event(LogEvents.authAccountRecoveryFailed);
        if (attempt?.returnIfStopped(
              route,
              result.errorCode,
              beforePop: () {
                // Clear the form before the two auth routes are unmounted.
                notifier.reset();
                _clearedAfterWipe = true;
              },
            ) ==
            true) {
          return;
        }
        setState(() {
          _isRecovering = false;
          _error = l10n.accountRecoveryFailed;
        });
        return;
      }

      if (handoff != null) {
        // The resumer installs the key after the Guest choice. Reading the
        // cloud here could fill the account before the Guest import.
        handoff = null;
      } else if (identity.isAuthenticated &&
          ref.read(localDataIdentityProvider) == identity) {
        await _installKey(
          email: credentials.email,
          password: credentials.password,
          salt: credentials.encryptionSalt,
        );
        if (!route.mounted) return;
      }

      AppLogger.instance.event(LogEvents.uiAccountRecoveryOk);
      Navigator.of(route).pop(true);
    } catch (error, stackTrace) {
      // Without the screen the sign-in may still have switched accounts; the
      // resumer then owns the hand-off.
      if (handoff != null && route.mounted) {
        pendingActions.undoRecoveryHandoff(handoff);
      }
      AppLogger.instance.event(
        LogEvents.authAccountRecoveryFailed,
        fields: {'cause': LogValue.errorType(error)},
        stackTrace: stackTrace,
      );
      if (route.mounted) {
        setState(() {
          _isRecovering = false;
          _error = l10n.accountRecoveryFailed;
        });
      }
    } finally {
      attempt?.close();
    }
  }

  /// Without a partition switch no resumer runs, so this screen installs.
  Future<void> _installKey({
    required String email,
    required String password,
    required Uint8List salt,
  }) => withSyncPasswordPromptsHeld(
    ref,
    () => installRecoveredSyncKey(
      context,
      ref,
      operation: PendingIdentityActionKind.enableSync.name,
      email: email,
      password: password,
      salt: salt,
    ),
  );

  /// Recovering another account while signed in has no key hand-off yet.
  void _reportOtherAccount(String? signedIn, String recovered) {
    if (signedIn?.trim().toLowerCase() == recovered.trim().toLowerCase()) {
      return;
    }
    AppLogger.instance.event(
      LogEvents.uiAnonymousSetupObserved,
      fields: {'phase': LogValue.token('recovery_key_handoff_unsupported')},
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final state = ref.watch(anonAccountRecoveryProvider);
    final notifier = ref.read(anonAccountRecoveryProvider.notifier);

    return SettingsScaffold(
      title: l10n.recoverAccount,
      leading: IconButton(
        icon: Transform.flip(
          flipX: Directionality.of(context) == TextDirection.rtl,
          child: const Icon(AppIcons.arrowBack),
        ),
        tooltip: l10n.back,
        // No result, like system back: `false` is reserved for the
        // stopped-account return, which also closes the calling screen.
        onPressed: _isRecovering ? null : () => Navigator.of(context).pop(),
      ),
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
            _Header(l10n: l10n),
            const SizedBox(height: AppSpacing.xl),
            RecoveryPhraseInput(
              words: state.words,
              wordValidation: state.wordValidation,
              onWordChanged: notifier.updateWord,
              onPhrasePasted: notifier.pastePhrase,
              getSuggestions: notifier.getSuggestions,
            ),
            const SizedBox(height: AppSpacing.m),
            SegmentMeter(
              filled: state.words.where((word) => word.isNotEmpty).length,
              segments: state.words.length,
              height: 4,
              semanticLabel: l10n.enterRecoveryPhrase,
            ),
            const SizedBox(height: AppSpacing.l),
            if (state.hasExcessWords || state.words.any((w) => w.isNotEmpty))
              _StatusBanner(state: state),
            if (_error != null) ...[
              const SizedBox(height: AppSpacing.l),
              _ErrorCard(message: _error!),
            ],
            const SizedBox(height: AppSpacing.xl),
            SizedBox(
              width: double.infinity,
              child: CtaButton(
                label: l10n.recoverAccount,
                busy: _isRecovering,
                onPressed: state.isValid && !_isRecovering ? _onRecover : null,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            const _TipsCard(),
          ],
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  final AppLocalizations l10n;
  const _Header({required this.l10n});

  @override
  Widget build(BuildContext context) {
    return Text(
      l10n.enterRecoveryPhraseDescription,
      style: AppTypography.supporting.copyWith(
        color: context.chroma.textTertiary,
        height: 1.5,
      ),
    );
  }
}

class _StatusBanner extends StatelessWidget {
  final AnonAccountRecoveryState state;
  const _StatusBanner({required this.state});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final isValid = state.isValid;
    final message = state.hasExcessWords
        ? l10n.recoveryPhraseTooManyWords
        : isValid
        ? l10n.recoveryPhraseValidReady
        : state.wordValidation.every((valid) => valid == true)
        ? l10n.recoveryPhraseInvalidChecksum
        : l10n.recoveryPhraseEnterAllWords;
    final tone = isValid ? context.chroma.success : context.chroma.textTertiary;
    final softTone = isValid
        ? context.chroma.successContainer
        : context.chroma.surface;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: softTone,
        borderRadius: AppRadius.rM,
        border: Border.all(
          color: isValid
              ? tone.withValues(alpha: 0.45)
              : context.chroma.borderSubtle,
          width: 1,
        ),
      ),
      child: Row(
        children: [
          Icon(
            isValid ? AppIcons.checkCircle : AppIcons.infoOutline,
            color: tone,
            size: 18,
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12.5,
                color: context.chroma.textSecondary,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ErrorCard extends StatelessWidget {
  final String message;
  const _ErrorCard({required this.message});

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
        ],
      ),
    );
  }
}

class _TipsCard extends StatelessWidget {
  const _TipsCard();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                AppIcons.helpOutline,
                color: context.chroma.textTertiary,
                size: 18,
              ),
              const SizedBox(width: AppSpacing.s),
              Text(
                l10n.recoveryPhraseTipsTitle,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: context.chroma.textPrimary,
                  height: 1.3,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.s),
          Text(
            l10n.recoveryPhraseTipsBody,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 12.5,
              color: context.chroma.textTertiary,
              height: 1.6,
            ),
          ),
        ],
      ),
    );
  }
}
