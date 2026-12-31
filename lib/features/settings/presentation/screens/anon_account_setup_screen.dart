// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/anon_auth/anon_auth_providers.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/logging/failure_diagnostics.dart';
import '../../../../services/sync/sync_providers.dart' show syncAuthProvider;
import '../../../../shared/providers/pending_identity_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../../shared/widgets/staged_progress_list.dart';
import '../../data/providers/settings_sync_controller.dart';
import '../widgets/anon_email_display_dialog.dart';
import '../widgets/recovery_phrase_confirm_dialog.dart';
import '../widgets/recovery_phrase_display.dart';
import '../widgets/settings_scaffold.dart';
import 'sync_settings_screen.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Visible stages of account creation after the phrase is verified. The key
/// derivation normally finished while the phrase was on screen, so the first
/// stage usually completes immediately and the network-bound signup is what
/// the user waits on.
enum _AccountCreationStage {
  securingPhrase,
  creatingAccount,
  preparingWorkspace,
}

class AnonAccountSetupScreen extends ConsumerStatefulWidget {
  const AnonAccountSetupScreen({super.key});

  @override
  ConsumerState<AnonAccountSetupScreen> createState() =>
      _AnonAccountSetupScreenState();
}

class _AnonAccountSetupScreenState
    extends ConsumerState<AnonAccountSetupScreen> {
  bool _hasAcknowledged = false;
  bool _syncChosen = false;
  bool _phraseRevealed = false;
  bool _isCreating = false;
  _AccountCreationStage _creationStage = _AccountCreationStage.securingPhrase;
  String? _error;
  late AnonAccountCreationNotifier _setup;
  late AnonAccountSetupPresentation _presentation;
  Future<void> Function()? _releaseAuthAuthority;

  @override
  void initState() {
    super.initState();
    _setup = ref.read(anonAccountCreationProvider.notifier);
    _presentation = _setup.beginPresentation();
    Future.microtask(() {
      if (mounted && _presentation.isCurrent) _setup.generatePhrase();
    });
  }

  @override
  void dispose() {
    _setup.endPresentation(_presentation);
    final release = _releaseAuthAuthority;
    _releaseAuthAuthority = null;
    if (release != null) _observeAuthorityRelease(release());
    AppLogger.instance.event(
      LogEvents.uiAnonymousSetupObserved,
      fields: {'phase': LogValue.token('disposed')},
    );
    super.dispose();
  }

  void _observeAuthorityRelease(Future<void> closing) {
    unawaited(
      closing.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            LogEvents.uiAnonymousSetupFailed,
            fields: {
              'reason': LogValue.token('authority_release_failed'),
              'errorRuntimeType': LogValue.errorType(error),
            },
          );
        },
      ),
    );
  }

  void _restartSetup() {
    _presentation = _setup.beginPresentation();
    _setup.generatePhrase();
    setState(() {
      _error = null;
      _isCreating = false;
      _hasAcknowledged = false;
      _syncChosen = false;
      _phraseRevealed = false;
    });
  }

  Future<void> _onContinue() async {
    AppLogger.instance.event(LogEvents.uiAnonymousSetupStarted);
    final l10n = AppLocalizations.of(context)!;

    final state = ref.read(anonAccountCreationProvider);
    if (state.phrase == null) {
      AppLogger.instance.event(
        LogEvents.uiAnonymousSetupFailed,
        fields: {'reason': LogValue.token('missing_phrase')},
      );
      return;
    }

    final phrase = List<String>.from(state.phrase!);
    AppLogger.instance.event(
      LogEvents.uiAnonymousSetupObserved,
      fields: {
        'phase': LogValue.token('phrase_captured'),
        'wordCount': LogValue.count(phrase.length),
      },
    );

    final confirmed = await RecoveryPhraseConfirmDialog.show(context, phrase);
    if (!confirmed || !mounted) return;

    setState(() {
      _isCreating = true;
      _creationStage = _AccountCreationStage.securingPhrase;
      _error = null;
    });

    final watch = Stopwatch()..start();
    final presentation = _presentation;
    final authService = ref.read(syncAuthProvider);
    bool Function()? authIsCurrent;
    Future<void> Function()? releaseAuthority;
    var authDispatched = false;
    var accountCreationSucceeded = false;
    PendingIdentityAction? anonymousSetupAction;
    PendingIdentityAction? previousIdentityAction;
    PendingIdentityActionNotifier? pendingActionNotifier;
    try {
      final capturedAuthority = authService.captureAnonymousSetupAuthority();
      authIsCurrent = () => capturedAuthority.isCurrent;
      releaseAuthority = capturedAuthority.close;
      _releaseAuthAuthority = releaseAuthority;
      capturedAuthority.requireCurrent();
      final credentials = await _setup.credentialsFor(
        phrase,
        presentation: presentation,
      );
      if (!mounted || !presentation.isCurrent) return;
      capturedAuthority.requireCurrent();

      if (credentials.email.isEmpty) {
        throw Exception('Failed to derive credentials - empty email');
      }

      if (authService.currentUser?.email?.toLowerCase() !=
          credentials.email.toLowerCase()) {
        final controller = ref.read(settingsSyncControllerProvider);
        previousIdentityAction = ref.read(pendingIdentityActionProvider);
        final notifier = ref.read(pendingIdentityActionProvider.notifier);
        final requestedIdentity = ref.read(localDataIdentityProvider);
        pendingActionNotifier = notifier;
        await controller.stagePendingAnonymousEncryptionSetup(
          email: credentials.email,
          password: credentials.password,
          salt: credentials.encryptionSalt,
          syncChosen: _syncChosen,
        );
        capturedAuthority.requireCurrent();
        if (!mounted || !presentation.isCurrent) return;
        if (previousIdentityAction case final previous?) {
          anonymousSetupAction = previous.withAnonymousAccountEmail(
            credentials.email,
          );
          notifier.replace(previous, anonymousSetupAction);
        } else {
          anonymousSetupAction = PendingIdentityAction(
            kind: PendingIdentityActionKind.enableSync,
            requestedFromIdentity: requestedIdentity,
            requestedAt: DateTime.now(),
            anonymousAccountEmail: credentials.email,
            anonymousAccountSetupOnly: true,
          );
          notifier.record(anonymousSetupAction);
        }

        if (mounted) {
          setState(
            () => _creationStage = _AccountCreationStage.creatingAccount,
          );
        }
        capturedAuthority.requireCurrent();
        authDispatched = true;
        final result = await authService.signUpWithEmail(
          email: credentials.email,
          password: credentials.password,
        );
        if (!result.success) {
          _restorePendingAction(
            pendingActionNotifier,
            anonymousSetupAction,
            previousIdentityAction,
          );
          if (result.requiresEmailConfirmation) {
            AppLogger.instance.event(
              LogEvents.authAnonymousConfirmationBlocked,
              fields: {
                'errorCode': LogValue.errorCode(
                  AppErrorCode.anonSignupConfirmationRequired,
                ),
              },
            );
          } else {
            final diagnosis = FailureDiagnostic.anonymousAccountResult(
              result.errorCode,
            );
            AppLogger.instance.event(
              diagnosis.anonymousAccountCreationEvent,
              fields: {
                ...diagnosis.fields,
                'phase': LogValue.token('signup'),
                'elapsedMs': LogValue.elapsed(watch.elapsed),
              },
            );
          }
          if (mounted) {
            setState(() {
              _isCreating = false;
              _error = l10n.accountCreationFailed;
            });
          }
          return;
        }
      }

      accountCreationSucceeded = true;
      final billing =
          previousIdentityAction?.requiresAnonymousSyncSetup == false;
      if (mounted && !billing && guestSyncAllowed(ref)) {
        await ref
            .read(settingsSyncControllerProvider)
            .resumePendingAnonymousEncryptionSetup();
      } else if (mounted && billing) {
        // The shell resumes the staged setup when billing grants sync access.
        AppLogger.instance.event(
          LogEvents.uiAnonymousSetupObserved,
          fields: {'phase': LogValue.token('sync_deferred_for_billing')},
        );
      }
      _setup.endPresentation(presentation);

      if (mounted) {
        _restorePendingAction(
          pendingActionNotifier,
          anonymousSetupAction,
          previousIdentityAction,
        );
        await AnonEmailDisplayDialog.show(context, credentials.email);
      }
      if (mounted) {
        Navigator.of(context).pop(true);
      }
    } catch (error, stackTrace) {
      if (!authDispatched &&
          (!presentation.isCurrent || authIsCurrent?.call() == false)) {
        AppLogger.instance.event(
          LogEvents.uiAnonymousSetupObserved,
          fields: {'phase': LogValue.token('cancelled_before_auth')},
        );
        if (mounted) {
          setState(() {
            _isCreating = false;
            _error = l10n.accountCreationFailed;
          });
        }
        return;
      }
      _restorePendingAction(
        pendingActionNotifier,
        anonymousSetupAction,
        previousIdentityAction,
      );
      if (accountCreationSucceeded) {
        AppLogger.instance.event(
          LogEvents.uiActionFailed,
          fields: {
            'operation': LogValue.name(PendingIdentityActionKind.enableSync),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.pendingIdentityActionResumeFailed,
            ),
          },
          error: error,
          stackTrace: stackTrace,
        );
        if (mounted) {
          setState(() {
            _isCreating = false;
            _error = l10n.syncError;
          });
          await Navigator.of(context).push<void>(
            platformPageRoute(builder: (_) => const SyncSettingsScreen()),
          );
        }
      } else {
        final diagnosis = FailureDiagnostic.authentication(error);
        AppLogger.instance.event(
          diagnosis.anonymousAccountCreationEvent,
          fields: {
            ...diagnosis.fields,
            'phase': LogValue.token(
              authDispatched ? 'signup' : _creationStage.name,
            ),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
          error: error,
          stackTrace: stackTrace,
        );
        if (!mounted) return;
        setState(() {
          _isCreating = false;
          _error = l10n.accountCreationFailed;
        });
      }
    } finally {
      _setup.endPresentation(presentation);
      if (identical(_releaseAuthAuthority, releaseAuthority)) {
        _releaseAuthAuthority = null;
      }
      final closing = releaseAuthority?.call();
      if (closing != null) _observeAuthorityRelease(closing);
    }
  }

  void _restorePendingAction(
    PendingIdentityActionNotifier? notifier,
    PendingIdentityAction? replacement,
    PendingIdentityAction? original,
  ) {
    // The rebuilt account shell owns this handoff after partition retirement.
    // A late signup cancellation must not strip its anonymous setup context.
    if (!mounted) {
      AppLogger.instance.event(
        LogEvents.uiAnonymousSetupObserved,
        fields: {'phase': LogValue.token('handoff_retained')},
      );
      return;
    }
    if (notifier == null || replacement == null) return;
    if (original == null) {
      notifier.clear(replacement);
    } else {
      notifier.restore(replacement, original);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final state = ref.watch(anonAccountCreationProvider);
    // Signup ends by switching the local partition; surface that as its own
    // stage whenever this screen is still visible for it.
    ref.listen(localDataPartitionAccessProvider, (_, access) {
      if (_isCreating &&
          access == LocalDataPartitionAccess.switching &&
          _creationStage == _AccountCreationStage.creatingAccount) {
        setState(
          () => _creationStage = _AccountCreationStage.preparingWorkspace,
        );
      }
    });

    return SettingsScaffold(
      title: l10n.createAnonymousAccount,
      leading: IconButton(
        icon: Transform.flip(
          flipX: Directionality.of(context) == TextDirection.rtl,
          child: const Icon(AppIcons.arrowBack),
        ),
        tooltip: l10n.back,
        onPressed: _isCreating ? null : () => Navigator.of(context).pop(false),
      ),
      child: state.phrase == null
          ? _error == null
                ? Center(
                    child: CircularProgressIndicator(
                      color: context.chroma.accent,
                    ),
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _ErrorCard(message: _error!),
                      const SizedBox(height: AppSpacing.l),
                      Interactive(
                        style: InteractiveStyle.cta,
                        semanticLabel: l10n.retry,
                        onTap: _restartSetup,
                        child: Text(l10n.retry),
                      ),
                    ],
                  )
          : SingleChildScrollView(
              padding: EdgeInsetsDirectional.fromSTEB(
                AppSpacing.l,
                AppSpacing.m,
                AppSpacing.l,
                24 + MediaQuery.of(context).padding.bottom,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  StateCard(
                    icon: AppIcons.warningAmberRounded,
                    tone: StateCardTone.warn,
                    title: l10n.recoveryPhraseImportant,
                    subtitle: l10n.recoveryPhraseWarning,
                    margin: EdgeInsets.zero,
                  ),
                  const SizedBox(height: AppSpacing.l),
                  RecoveryPhraseDisplay(
                    words: state.phrase!,
                    initiallyBlurred: true,
                    onRevealedChanged: (revealed) =>
                        setState(() => _phraseRevealed = revealed),
                    onCopied: () {
                      AppFeedback.success(context, l10n.phraseCopied);
                    },
                  ),
                  const SizedBox(height: AppSpacing.l),
                  _AcknowledgmentRow(
                    value: _hasAcknowledged,
                    onChanged: _isCreating
                        ? null
                        : (v) => setState(() => _hasAcknowledged = v),
                    title: l10n.saveRecoveryPhrase,
                    subtitle: l10n.saveRecoveryPhraseAcknowledge,
                  ),
                  const SizedBox(height: AppSpacing.l),
                  _AcknowledgmentRow(
                    value: _syncChosen,
                    onChanged: _isCreating
                        ? null
                        : (v) => setState(() => _syncChosen = v),
                    title: l10n.anonymousAccountSyncChoiceTitle,
                    subtitle: l10n.anonymousAccountSyncChoiceBody,
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: AppSpacing.l),
                    _ErrorCard(message: _error!),
                  ],
                  if (_isCreating) ...[
                    const SizedBox(height: AppSpacing.l),
                    _CreationProgress(l10n: l10n, stage: _creationStage),
                  ],
                  const SizedBox(height: AppSpacing.xl),
                  SizedBox(
                    width: double.infinity,
                    child: Interactive(
                      style: InteractiveStyle.cta,
                      onTap: _hasAcknowledged && _phraseRevealed && !_isCreating
                          ? _onContinue
                          : null,
                      enabled:
                          _hasAcknowledged && _phraseRevealed && !_isCreating,
                      semanticLabel: l10n.continueButton,
                      child: _isCreating
                          ? const SizedBox(
                              height: 20,
                              width: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Text(
                              l10n.continueButton,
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

class _CreationProgress extends StatelessWidget {
  const _CreationProgress({required this.l10n, required this.stage});

  final AppLocalizations l10n;
  final _AccountCreationStage stage;

  @override
  Widget build(BuildContext context) {
    String label(_AccountCreationStage candidate) => switch (candidate) {
      _AccountCreationStage.securingPhrase =>
        l10n.anonAccountSetupStageSecuringPhrase,
      _AccountCreationStage.creatingAccount =>
        l10n.anonAccountSetupStageCreatingAccount,
      _AccountCreationStage.preparingWorkspace =>
        l10n.anonAccountSetupStagePreparingWorkspace,
    };
    return Semantics(
      liveRegion: true,
      label: label(stage),
      child: StagedProgressList(
        key: const ValueKey('anon-account-creation-progress'),
        steps: [
          for (final candidate in _AccountCreationStage.values)
            StagedProgressStep(
              label: label(candidate),
              status: candidate.index < stage.index
                  ? StagedProgressStatus.complete
                  : candidate == stage
                  ? StagedProgressStatus.active
                  : StagedProgressStatus.pending,
            ),
        ],
      ),
    );
  }
}

class _AcknowledgmentRow extends StatelessWidget {
  final bool value;
  final ValueChanged<bool>? onChanged;
  final String title;
  final String subtitle;

  const _AcknowledgmentRow({
    required this.value,
    required this.onChanged,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    final disabled = onChanged == null;
    final toggle = disabled ? null : () => onChanged!(!value);
    final row = Interactive(
      style: InteractiveStyle.plan,
      onTap: toggle,
      enabled: !disabled,
      semanticLabel: title,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AnimatedContainer(
            duration: AppMotion.accessible(context, AppMotion.fast),
            width: 22,
            height: 22,
            decoration: BoxDecoration(
              color: value ? context.chroma.accent : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: value
                    ? context.chroma.accent
                    : context.chroma.textDisabled,
                width: 2,
              ),
            ),
            alignment: Alignment.center,
            child: value
                ? const Icon(AppIcons.check, size: 14, color: Colors.white)
                : null,
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                    color: context.chroma.textPrimary,
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.textTertiary,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    return Semantics(
      container: true,
      checked: value,
      enabled: !disabled,
      label: '$title. $subtitle',
      onTap: toggle,
      excludeSemantics: true,
      child: row,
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
