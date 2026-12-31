// SPDX-License-Identifier: MIT
import '../../../../core/config/backend_build_profile.dart';

// ignore_for_file: use_build_context_synchronously

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../../core/async/bounded.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/providers/pending_identity_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../data/providers/settings_sync_controller.dart';
import '../widgets/initial_sync_choice_dialog.dart';
import '../widgets/legacy_guest_workspace_offer.dart'
    show showLegacyGuestSyncConfirmation;
import '../widgets/settings_scaffold.dart';
import '../widgets/sync_passphrase_dialog.dart';
import '../widgets/sync_unlock_prompt_host.dart'
    show syncUnlockPromptCoordinatorProvider;
import '../widgets/sync_reset_paused_dialog.dart';
import '../widgets/settings_card.dart';
import '../widgets/settings_row.dart';
import '../widgets/sync_sections/device_management_section.dart';
import '../widgets/sync_sections/sync_auth_section.dart';
import '../widgets/sync_sections/sync_grace_period_banner.dart';
import '../widgets/sync_sections/sync_options_section.dart';
import '../../../../core/config/paywall_copy.dart';
import '../widgets/sync_sections/sync_status_header.dart';
import '../widgets/sync_sections/sync_stopped_account_section.dart';
import '../widgets/sync_hero.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import 'sync_conflicts_screen.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

part 'sync_settings_passphrase_flows.dart';

/// The shell resumes a deferred setup when the Guest offer settles.
bool guestSyncAllowed(WidgetRef ref) {
  final scope = ref.context.getInheritedWidgetOfExactType<GuestChoiceScope>();
  return !ref.read(localDataSyncConfirmationProvider).isRequired &&
      (scope == null ||
          scope.outcome.value ==
              (identity: ref.read(localDataIdentityProvider), failed: false));
}

/// The import gate itself reports sync as off, so use the stored choice.
Future<bool> guestSyncWouldEnableAccount(WidgetRef ref) async {
  if (!ref.read(isAnonymousSyncAccountProvider)) return false;
  try {
    return await ref.read(syncUnlockEnablementProvider.future) !=
        SyncUnlockEnablement.enabled;
  } catch (error, stackTrace) {
    // When the device choice is unreadable, disclose the full scope.
    AppLogger.instance.event(
      LogEvents.settingsLegacyGuestWorkspacePromptDegraded,
      fields: {'phase': LogValue.token('read_sync_choice')},
      error: error,
      stackTrace: stackTrace,
    );
    return true;
  }
}

/// The explicit Guest confirmation can precede provisioning. In that case
/// setup will start the first cycle when the account key is verified.
Future<void> enableConfirmedGuestSync(
  WidgetRef ref,
  LocalDataIdentity identity,
) async {
  if (!ref.read(isAnonymousSyncAccountProvider) ||
      ref.read(localDataIdentityProvider) != identity ||
      ref.read(localDataSyncConfirmationProvider).isRequired) {
    return;
  }
  final auth = ref.read(syncAuthProvider);
  if (auth.userId != identity.userId) return;
  final authority = auth.captureAccountOperationAuthority();
  try {
    authority.requireCurrent();
    if (ref.read(isSyncReadyProvider)) {
      await ref
          .read(syncUnlockControllerProvider)
          .completeVerifiedUnlock(
            authority: authority,
            resetFailedAttempts: false,
          );
    } else {
      await ref.read(settingsSyncControllerProvider).setSyncEnabled(true);
    }
  } finally {
    await authority.close();
  }
}

typedef _SyncSettingsTraceState = ({
  bool authenticated,
  bool encryptionReady,
  bool syncReady,
  bool? hasSalt,
});

class SyncSettingsScreen extends ConsumerStatefulWidget {
  const SyncSettingsScreen({super.key, this.confirmedPassphraseReset = false});

  /// The shared forgot-passphrase dialog has already confirmed the wipe.
  final bool confirmedPassphraseReset;

  @override
  ConsumerState<SyncSettingsScreen> createState() => _SyncSettingsScreenState();
}

class _SyncSettingsScreenState extends ConsumerState<SyncSettingsScreen> {
  late final _passphraseFlows = _SyncSettingsPassphraseFlows(this);
  final _syncErrorFeedback = SyncErrorFeedback();
  bool _isSyncing = false;
  bool _hasShownPassphrasePrompt = false;
  VoidCallback? _releasePromptReservation;
  VoidCallback? _stopWaitingForPromptRelease;
  bool _isAuthInProgress = false;
  bool _encryptionLookupFailed = false;
  bool _keyRestoreAttempted = false;
  bool _isRecoveringMalformedPendingIdentity = false;
  _SyncSettingsTraceState? _lastLoggedTraceState;

  @override
  void initState() {
    super.initState();
    AppLogger.instance.event(
      LogEvents.uiSyncSettingsObserved,
      fields: {'phase': LogValue.token('opened')},
    );
    final resetOffered = ref.read(syncIdentityResetOfferedProvider);
    if (widget.confirmedPassphraseReset && !resetOffered) {
      // A route confirmed before the pause: explain it, wipe nothing, and
      // continue as an ordinary visit once the dialog closes.
      _isAuthInProgress = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        try {
          await showPassphraseResetPausedDialog(
            context,
            entry: SyncResetPauseEntry.oldRoute,
          );
        } finally {
          if (mounted) setState(() => _isAuthInProgress = false);
        }
      });
      _tryRestoreEncryptionKey();
    } else if (widget.confirmedPassphraseReset) {
      final controller = ref.read(settingsSyncControllerProvider);
      _hasShownPassphrasePrompt = true;
      _isAuthInProgress = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        try {
          await _passphraseFlows._handleForgotPassphrase(context);
        } catch (error, stackTrace) {
          controller.cancelLocalAccountReset();
          AppLogger.instance.event(
            LogEvents.uiActionFailed,
            error: error,
            stackTrace: stackTrace,
          );
          if (mounted) {
            AppFeedback.error(context, AppLocalizations.of(context)!.syncError);
          }
        } finally {
          if (mounted) setState(() => _isAuthInProgress = false);
        }
      });
    } else {
      _tryRestoreEncryptionKey();
    }
    _loadAttachmentSyncSetting();
  }

  @override
  void dispose() {
    _stopWaitingForPromptRelease?.call();
    _releasePromptReservation?.call();
    _syncErrorFeedback.dispose();
    super.dispose();
  }

  Future<void> _tryRestoreEncryptionKey() async {
    if (!BackendBuildProfile.selected.isConfigured) return;
    final controller = ref.read(settingsSyncControllerProvider);
    _keyRestoreAttempted = false;
    try {
      bool blocked() =>
          ref.read(isAnonymousSyncAccountProvider) && !guestSyncAllowed(ref);
      if (blocked()) return;
      await controller.tryRestoreEncryptionKeyAndPullApiKeys();
      if (!mounted || blocked()) return;
      await controller.resumePendingAnonymousEncryptionSetup();
    } catch (error, stackTrace) {
      _encryptionLookupFailed = true;
      // Resume's controller owns its terminal event; restore/pull failures
      // still need this screen's reporting boundary.
      if (!hasReportedAnonymousSetupFailure(error)) {
        AppLogger.instance.event(
          error is LoggableError &&
                  error.errorCode == AppErrorCode.syncCloudReadOutcomeUnknown
              ? LogEvents.settingsPendingAnonymousSetupTimedOut
              : LogEvents.settingsPendingAnonymousSetupFailed,
          fields: {
            'state': LogValue.token('resume_failed'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.pendingIdentityActionResumeFailed,
            ),
          },
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    if (mounted) {
      setState(() {
        _keyRestoreAttempted = true;
      });
    }
  }

  Future<void> _loadAttachmentSyncSetting() async {
    if (!BackendBuildProfile.selected.isConfigured) return;
    final enabled = await ref
        .read(settingsSyncControllerProvider)
        .loadAttachmentSyncSetting();
    if (mounted) {
      ref.read(attachmentSyncEnabledProvider.notifier).state = enabled;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    if (!BackendBuildProfile.selected.isConfigured) {
      return SettingsScaffold(
        title: l10n.syncSettings,
        child: Center(
          child: Semantics(liveRegion: true, child: Text(l10n.notConfigured)),
        ),
      );
    }
    final isAuthenticated = ref.watch(isSyncAuthenticatedProvider);
    final showStoppedAccount =
        !isAuthenticated &&
        ref.watch(syncIdentityResetOfferedProvider) &&
        ref.watch(syncStoppedAccountFlagProvider) ==
            SyncStoppedAccountFlag.oldBuildWipe;
    final ownedResetPending =
        ref.watch(syncUnlockStateProvider).reason ==
        SyncUnlockReason.ownedResetPending;
    final isEncryptionReady =
        ref.watch(isSyncEncryptionReadyProvider) && !ownedResetPending;
    final isReady = ref.watch(isSyncReadyProvider) && !ownedResetPending;
    final anonymous =
        isAuthenticated && ref.watch(isAnonymousSyncAccountProvider);
    final needsGuestConfirmation =
        anonymous && ref.watch(localDataSyncConfirmationProvider).isRequired;
    void confirmGuestSync() {
      if (ref.read(localDataSyncConfirmationProvider).isRequired) {
        showLegacyGuestSyncConfirmation(context: context, ref: ref);
      }
    }

    final syncChoice = isReady && anonymous
        ? ref.watch(syncUnlockEnablementProvider).asData?.value
        : null;
    final explicitlyOff = syncChoice == SyncUnlockEnablement.disabled;
    final stagedSetup = anonymous && !isEncryptionReady
        ? ref.watch(hasPendingAnonymousSetupProvider)
        : const AsyncData(false);
    final noStagedSetup = stagedSetup.asData?.value == false;
    final heroSyncStatus = ref.watch(syncPresentationStatusProvider).value;
    final userEmail = ref.watch(syncUserEmailProvider);
    final hasSalt = ref.watch(hasSyncSaltProvider);
    final pendingEncryptionIdentity = ref.watch(
      hasPendingSyncEncryptionIdentityProvider,
    );
    final resumingIdentityAction = ref.watch(resumingIdentityActionProvider);
    final hasPendingEncryptionIdentity =
        pendingEncryptionIdentity.value == true;
    final hasMalformedPendingEncryptionIdentity =
        pendingEncryptionIdentity.hasError;

    _logTraceIfChanged((
      authenticated: isAuthenticated,
      encryptionReady: isEncryptionReady,
      syncReady: isReady,
      hasSalt: hasSalt.value,
    ));

    final hasSaltLoaded =
        hasSalt.hasValue && !hasSalt.isLoading && !hasSalt.hasError;
    final promptShownThisSession = ref.watch(passphrasePromptShownProvider);
    if (isAuthenticated &&
        !isEncryptionReady &&
        !_hasShownPassphrasePrompt &&
        !_isAuthInProgress &&
        !_encryptionLookupFailed &&
        noStagedSetup &&
        hasSaltLoaded &&
        pendingEncryptionIdentity.hasValue &&
        !promptShownThisSession &&
        _keyRestoreAttempted) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (mounted && !_hasShownPassphrasePrompt && !_isAuthInProgress) {
          final alreadyPrompted = ref.read(passphrasePromptShownProvider);
          if (alreadyPrompted) return;
          final isStillAuthenticated = ref.read(isSyncAuthenticatedProvider);
          if (!isStillAuthenticated) return;
          final encryptionService = ref.read(syncEncryptionProvider.notifier);
          if (encryptionService.isInitialized &&
              ref.read(syncUnlockStateProvider).reason !=
                  SyncUnlockReason.ownedResetPending) {
            return;
          }

          final reservation = ref.read(passphrasePromptReservationProvider);
          if (reservation.owner != null) {
            if (_releasePromptReservation == null) {
              _stopWaitingForPromptRelease ??= reservation.onRelease(() {
                _stopWaitingForPromptRelease = null;
                if (mounted) setState(() {});
              });
            }
            return;
          }
          final owner = reservation.owner = Object();
          void release() {
            reservation.release(owner);
          }

          _releasePromptReservation = release;
          bool admitted() =>
              mounted &&
              identical(reservation.owner, owner) &&
              !_isAuthInProgress &&
              !_hasShownPassphrasePrompt &&
              ref.read(isSyncAuthenticatedProvider) &&
              !ref.read(passphrasePromptShownProvider);
          void commit() {
            _hasShownPassphrasePrompt = true;
            ref.read(passphrasePromptShownProvider.notifier).state = true;
          }

          AppLogger.instance.event(LogEvents.uiSyncPassphrasePromptStarted);
          try {
            await _passphraseFlows._autoPromptForPassphrase(
              context,
              admitted,
              commit,
            );
          } catch (error, stackTrace) {
            AppLogger.instance.event(
              LogEvents.uiActionFailed,
              error: error,
              stackTrace: stackTrace,
            );
            if (admitted()) commit();
            _reportEncryptionLookupFailure(context);
          } finally {
            release();
            _releasePromptReservation = null;
          }
        }
      });
    }

    if (resumingIdentityAction?.kind == PendingIdentityActionKind.enableSync) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        final action = ref
            .read(resumingIdentityActionProvider.notifier)
            .take(PendingIdentityActionKind.enableSync);
        if (action == null) return;
        _isAuthInProgress = true;
        try {
          await _continueAfterAuthentication(context);
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.uiActionFailed,
            fields: {
              'operation': LogValue.name(action.kind),
              'errorCode': LogValue.errorCode(
                AppErrorCode.pendingIdentityActionResumeFailed,
              ),
            },
          );
          _isAuthInProgress = false;
        }
      });
    }

    return SettingsScaffold(
      title: l10n.syncSettings,
      child: ListView(
        padding: EdgeInsets.only(
          top: AppSpacing.s,
          bottom: 24 + MediaQuery.of(context).padding.bottom,
        ),
        children: [
          SyncHero(
            enabled: isReady && (ref.watch(syncEnabledProvider).value ?? false),
            busy: _isSyncing || ref.watch(isSyncInProgressProvider),
            status: showStoppedAccount
                ? l10n.syncNotConfigured
                : heroSyncStatus == null
                ? l10n.checkingSyncStatus
                : syncPresentationLabel(l10n, heroSyncStatus),
            showAccountScope:
                anonymous && syncChoice != SyncUnlockEnablement.enabled,
            onSyncNow: isReady && needsGuestConfirmation
                ? confirmGuestSync
                : isReady &&
                      (explicitlyOff ||
                          (ref.watch(deviceSyncAdmissionProvider).value ??
                              false))
                ? () => _syncNow(context)
                : null,
          ),
          if (!isAuthenticated) ...[
            if (showStoppedAccount) const SyncStoppedAccountSection(),
            Padding(
              padding: const EdgeInsetsDirectional.all(16),
              child: CtaButton(
                label: l10n.signInToSync,
                icon: AppIcons.login,
                onPressed: () => _showAuthDialog(context),
              ),
            ),
          ] else ...[
            SectionHeader(label: l10n.syncAccount),
            DeviceManagementSection(
              userEmail: userEmail ?? l10n.unknown,
              onSignOut: () => _signOut(context),
              showAttachmentToggle: isReady,
            ),
            SectionHeader(label: l10n.encryption),
            if (hasMalformedPendingEncryptionIdentity && noStagedSetup)
              SettingsCard(
                children: [
                  SettingsRow(
                    icon: AppIcons.warningAmber,
                    iconColor: context.chroma.danger,
                    title: l10n.syncError,
                    rightText: _isRecoveringMalformedPendingIdentity
                        ? null
                        : l10n.retry,
                    trailing: _isRecoveringMalformedPendingIdentity
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : null,
                    showChevron: !_isRecoveringMalformedPendingIdentity,
                    onTap: _isRecoveringMalformedPendingIdentity
                        ? null
                        : () => _recoverMalformedPendingEncryptionIdentity(
                            context,
                          ),
                    semanticLabel: '${l10n.syncError}. ${l10n.retry}',
                  ),
                ],
              )
            else if (stagedSetup.isLoading ||
                (!isEncryptionReady &&
                    (hasSalt.isLoading ||
                        (!hasSalt.hasValue && !hasSalt.hasError))))
              SettingsCard(
                children: [
                  SettingsRow(icon: AppIcons.lock, title: l10n.loading),
                ],
              )
            else if (stagedSetup.hasError ||
                stagedSetup.value == true ||
                (_encryptionLookupFailed && !hasPendingEncryptionIdentity) ||
                (!isEncryptionReady && hasSalt.hasError))
              SettingsCard(
                children: [
                  SettingsRow(
                    icon: AppIcons.warningAmber,
                    iconColor: context.chroma.danger,
                    title: l10n.syncError,
                    rightText: l10n.retry,
                    semanticLabel: '${l10n.syncError}. ${l10n.retry}',
                    onTap: () {
                      if (needsGuestConfirmation) return confirmGuestSync();
                      setState(() {
                        _encryptionLookupFailed = false;
                        _hasShownPassphrasePrompt = false;
                      });
                      ref.read(passphrasePromptShownProvider.notifier).state =
                          false;
                      if (anonymous) {
                        final guest = context
                            .getInheritedWidgetOfExactType<GuestChoiceScope>();
                        final identity = ref.read(localDataIdentityProvider);
                        retryAnonymousSetupInspection(
                          ref.container,
                          retryGuestCheck:
                              guest?.outcome.value ==
                              (identity: identity, failed: true),
                        );
                      }
                      ref.invalidate(hasSyncSaltProvider);
                      ref.invalidate(syncCloudAccountStateProvider);
                      _tryRestoreEncryptionKey();
                    },
                  ),
                ],
              )
            else
              SyncAuthSection(
                isEncryptionReady: isEncryptionReady,
                hasSalt: !ownedResetPending && hasSalt.value == true,
                ownedResetPending: ownedResetPending,
                hasPendingEncryptionIdentity: hasPendingEncryptionIdentity,
                onUnlock: () => _passphraseFlows._showPassphraseDialog(
                  context,
                  isNewUser:
                      ownedResetPending ||
                      hasPendingEncryptionIdentity ||
                      hasSalt.value == false,
                  isPendingIdentityRetry: hasPendingEncryptionIdentity,
                ),
                onChangePassphrase: () =>
                    _passphraseFlows._showChangePassphraseDialog(context),
              ),
            if (isReady) ...[
              SyncGracePeriodBanner(
                onUpgrade: () => context.pushRoute(const SubscriptionRoute()),
              ),
              SectionHeader(label: l10n.syncControls),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: AppSpacing.l),
                child: SyncControls(),
              ),
              SectionHeader(label: l10n.syncOptions),
              SyncOptionsSection(
                onConflictsTap: () => Navigator.push(
                  context,
                  platformPageRoute(
                    builder: (_) => const SyncConflictsScreen(),
                  ),
                ),
                onSyncingChanged: (v) => setState(() => _isSyncing = v),
                onWipeCleanup: () {
                  _hasShownPassphrasePrompt = true;
                },
              ),
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(20, 10, 20, 0),
                child: Text(
                  l10n.encryptionNote,
                  style: AppTypography.note.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  void _logTraceIfChanged(_SyncSettingsTraceState traceState) {
    if (_lastLoggedTraceState == traceState) return;
    _lastLoggedTraceState = traceState;
    AppLogger.instance.event(
      LogEvents.uiSyncSettingsTrace,
      fields: {
        'authenticated': LogValue.flag(traceState.authenticated),
        'encryptionReady': LogValue.flag(traceState.encryptionReady),
        'syncReady': LogValue.flag(traceState.syncReady),
        if (traceState.hasSalt case final value?)
          'hasSalt': LogValue.flag(value),
      },
    );
  }

  Future<void> _recoverMalformedPendingEncryptionIdentity(
    BuildContext context,
  ) async {
    if (_isRecoveringMalformedPendingIdentity) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _isRecoveringMalformedPendingIdentity = true);

    final (:result, :isCurrent) = await ref
        .read(settingsSyncControllerProvider)
        .discardMalformedPendingEncryptionIdentity();
    if (!mounted) return;

    setState(() => _isRecoveringMalformedPendingIdentity = false);
    if (result != MalformedPendingIdentityRecoveryResult.restarted ||
        !isCurrent()) {
      AppFeedback.error(context, l10n.syncError);
      return;
    }

    _hasShownPassphrasePrompt = true;
    ref.read(passphrasePromptShownProvider.notifier).state = true;
    ref.invalidate(hasPendingSyncEncryptionIdentityProvider);
    await _passphraseFlows._showPassphraseDialog(
      context,
      isNewUser: true,
      isBindingCurrent: isCurrent,
    );
  }

  Future<void> _showAuthDialog(BuildContext context) async {
    AppLogger.instance.event(LogEvents.uiSyncAuthStarted);

    _isAuthInProgress = true;
    try {
      final success = await signInThenContinue(
        context: context,
        ref: ref,
        action: PendingIdentityAction(
          kind: PendingIdentityActionKind.enableSync,
          requestedFromIdentity: ref.read(localDataIdentityProvider),
          requestedAt: DateTime.now(),
        ),
        showAuthDialog: ref.read(identityDialogLauncherProvider),
        continueAction: () => _continueAfterAuthentication(context),
      );

      if (!success) {
        AppLogger.instance.event(
          LogEvents.uiSyncAuthObserved,
          fields: {'state': LogValue.token('not_completed')},
        );
        _isAuthInProgress = false;
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        error: error,
        stackTrace: stackTrace,
      );
      _reportEncryptionLookupFailure(context);
    } finally {
      _isAuthInProgress = false;
    }
  }

  Future<void> _continueAfterAuthentication(BuildContext context) async {
    try {
      await _resolveAuthenticatedEncryption(context);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        error: error,
        stackTrace: stackTrace,
      );
      _reportEncryptionLookupFailure(context);
    } finally {
      _isAuthInProgress = false;
    }
  }

  void _reportEncryptionLookupFailure(BuildContext context) {
    if (!mounted) return;
    setState(() => _encryptionLookupFailed = true);
    AppFeedback.error(context, AppLocalizations.of(context)!.syncError);
  }

  Future<void> _resolveAuthenticatedEncryption(BuildContext context) async {
    if (!mounted) {
      _isAuthInProgress = false;
      return;
    }

    final l10n = AppLocalizations.of(context)!;

    AppLogger.instance.event(LogEvents.uiSyncAuthOk);

    _hasShownPassphrasePrompt = true;

    ref.invalidate(isSyncAuthenticatedProvider);
    ref.invalidate(syncUserEmailProvider);
    ref.invalidate(hasSyncSaltProvider);

    AppFeedback.success(context, l10n.signInSuccess);

    await Future.delayed(const Duration(milliseconds: 100));

    final encryption = ref.read(syncEncryptionProvider.notifier);
    if (encryption.isInitialized) {
      ref.invalidate(isSyncEncryptionReadyProvider);
      ref.invalidate(hasPendingSyncEncryptionIdentityProvider);
      ref.invalidate(isSyncReadyProvider);
      _isAuthInProgress = false;
      return;
    }

    final controller = ref.read(settingsSyncControllerProvider);
    final accountState = await controller.getCloudAccountState();
    final isGenerationReauthentication =
        accountState == SyncCloudAccountState.reauthenticationRequired;
    final existingSalt = isGenerationReauthentication
        ? null
        : await controller.getStoredSalt();
    final needsNewPassphrase =
        !isGenerationReauthentication && existingSalt == null;

    if (!mounted) return;

    if (needsNewPassphrase) {
      if (ref.read(isAnonymousSyncAccountProvider) &&
          ref.read(hasPendingAnonymousSetupProvider).asData?.value != false) {
        return;
      }
      await _passphraseFlows._showPassphraseDialog(context, isNewUser: true);
    } else {
      await _passphraseFlows._showPassphraseDialog(
        context,
        isNewUser: false,
        isGenerationReauthentication: isGenerationReauthentication,
      );
    }

    _isAuthInProgress = false;
  }

  Future<void> _applyPassphrase(
    BuildContext context, {
    required AppLocalizations l10n,
    required SettingsSyncController controller,
    required String passphrase,
    required bool wasAlreadyEnabled,
    required bool isNewUser,
    required bool isPendingIdentityRetry,
    required bool isGenerationReauthentication,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    _showProgress(
      messenger,
      context,
      isNewUser ? l10n.settingUpEncryption : l10n.decryptingData,
      const Duration(seconds: 30),
    );

    SettingsSyncReconciliation? reconciliation;
    var resetActivationOwnsConsent = false;
    try {
      if (isNewUser) {
        final error = isPendingIdentityRetry
            ? await controller.resumePendingEncryptionIdentity(passphrase)
            : await controller.initializeAndStoreEncryptionIdentity(passphrase);

        if (error != null) {
          controller.cancelLocalAccountReset();
          if (!await controller.hasPendingEncryptionIdentity()) {
            await controller.clearEncryptionKey();
          }
          if (mounted) {
            final isMappedError =
                error ==
                    SettingsSyncController.pendingIdentityMissingErrorCode ||
                error ==
                    SettingsSyncController
                        .pendingIdentityPassphraseMismatchErrorCode ||
                error ==
                    SettingsSyncController.syncRequiresSubscriptionErrorCode ||
                error == SettingsSyncController.syncServerWriteDeniedErrorCode;
            if (!isMappedError) {
              AppLogger.instance.event(
                LogEvents.syncPassphraseIdentityInitializationFailed,
                error: error,
                stackTrace: StackTrace.current,
              );
            }
            final errorMessage = switch (error) {
              SettingsSyncController.pendingIdentityMissingErrorCode =>
                l10n.syncError,
              SettingsSyncController
                  .pendingIdentityPassphraseMismatchErrorCode =>
                l10n.wrongPassphrase,
              SettingsSyncController.syncRequiresSubscriptionErrorCode =>
                PaywallCopy.showPaidFeatureReminders
                    ? l10n.syncRequiresSubscription
                    : l10n.syncServerWriteDenied,
              SettingsSyncController.syncServerWriteDeniedErrorCode =>
                l10n.syncServerWriteDenied,
              _ => l10n.syncError,
            };
            AppFeedback.error(context, errorMessage);
          }
          return;
        }

        await controller.clearAllSyncIds();
        await controller.enqueueAllForInitialSync();
        resetActivationOwnsConsent = true;
        await controller.completeLocalAccountReset();

        await controller.pushApiKeys();

        _triggerBackgroundSync();

        ref.invalidate(syncEnabledProvider);
        ref.invalidate(isSyncAuthenticatedProvider);
        ref.invalidate(isSyncEncryptionReadyProvider);
        ref.invalidate(isSyncReadyProvider);
        ref.invalidate(pendingSyncCountProvider);
        ref.invalidate(hasSyncSaltProvider);

        if (mounted) {
          AppFeedback.success(context, l10n.syncEnabled);
        }
      } else {
        if (!isGenerationReauthentication) {
          reconciliation = await controller.beginInitialSyncReconciliation();
        }
        final unlockController = SyncUnlockController(
          controller,
          startBackgroundSync: _triggerBackgroundSync,
        );
        final unlockAttempt = await unlockController.verifyPassphrase(
          passphrase,
          isGenerationReauthentication: isGenerationReauthentication,
        );
        final rejected =
            unlockAttempt.status == SyncUnlockAttemptStatus.wrongPassphrase ||
            unlockAttempt.status == SyncUnlockAttemptStatus.lockedOut;
        if (rejected) {
          if (mounted) AppFeedback.clear(context);
          if (mounted) {
            await _passphraseFlows._showPassphraseDialog(
              context,
              isNewUser: false,
              isGenerationReauthentication: isGenerationReauthentication,
              errorMessage: l10n.wrongPassphrase,
              remainingAttempts: unlockAttempt.remainingAttempts ?? 0,
            );
          }
          return;
        }

        final generationReauthentication =
            unlockAttempt.generationReauthentication;
        final salt = unlockAttempt.salt;
        if (unlockAttempt.isVerified && salt != null) {
          if (generationReauthentication != null) {
            AppFeedback.clear(context);
            final reconciled = await _reconcileResetGeneration(
              context,
              controller: controller,
              messenger: messenger,
              reauthentication: generationReauthentication,
              onResetActivation: () => resetActivationOwnsConsent = true,
            );
            if (!reconciled) return;

            ref.invalidate(syncEnabledProvider);
            ref.invalidate(isSyncAuthenticatedProvider);
            ref.invalidate(isSyncEncryptionReadyProvider);
            ref.invalidate(isSyncReadyProvider);
            ref.invalidate(pendingSyncCountProvider);
            ref.invalidate(hasSyncSaltProvider);

            if (mounted) {
              AppFeedback.success(context, l10n.syncEnabled);
            }
            return;
          }

          bool isFirstTimeSetup = !wasAlreadyEnabled;
          if (isFirstTimeSetup) {
            final conversationRepo = ref.read(conversationRepositoryProvider);
            final syncedCount = await conversationRepo
                .countSyncedConversations();
            if (syncedCount > 0) {
              isFirstTimeSetup = false;
            }
          }

          if (isFirstTimeSetup) {
            final conversationRepo = ref.read(conversationRepositoryProvider);
            final localCount = await conversationRepo.countConversations();
            final cloudStats = await controller.getCloudDataStats();

            if (localCount > 0 && cloudStats.hasData && mounted) {
              AppFeedback.clear(context);

              final choice = await showAppDialog<InitialSyncChoice>(
                context: context,
                barrierDismissible: false,
                builder: (context) => InitialSyncChoiceDialog(
                  localConversationCount: localCount,
                  cloudStats: cloudStats,
                  keepDeviceOffered: ref.read(syncIdentityResetOfferedProvider),
                ),
              );

              if (choice == null || choice == InitialSyncChoice.cancelled) {
                await controller.setSyncEnabled(false);
                await controller.clearEncryptionKey();
                ref.invalidate(syncEnabledProvider);
                ref.invalidate(isSyncEncryptionReadyProvider);
                return;
              }

              if (mounted) {
                _showProgress(messenger, context, switch (choice) {
                  InitialSyncChoice.keepBoth => l10n.syncConfiguring,
                  InitialSyncChoice.deviceWins => l10n.syncUploadingDeviceData,
                  _ => l10n.syncDownloadingCloudData,
                }, const Duration(seconds: 60));
              }

              if (choice == InitialSyncChoice.keepBoth) {
                // As with an empty cloud: keep the verified identity and
                // upload local rows as new ones next to the cloud's.
                await controller.clearAllSyncIds();
                await controller.enqueueAllForInitialSync();
              } else if (choice == InitialSyncChoice.deviceWins) {
                final identityError = await _resetAndStoreIdentity(
                  controller,
                  salt,
                );
                if (identityError != null) {
                  await controller.clearEncryptionKey();
                  throw StateError(identityError);
                }
                await controller.clearAllSyncIds();
                await controller.enqueueAllForInitialSync();
                await controller.completeLocalAccountReset(activateSync: false);
              } else {
                await conversationRepo.hardWipeAllLocalData();
                await controller.clearQueue();
                await controller.clearAllSyncIds();
                await controller.clearSyncState();
              }
            } else if (localCount > 0) {
              await controller.clearAllSyncIds();
              await controller.enqueueAllForInitialSync();
            }
          }

          if (!mounted) return;
          reconciliation?.complete();
          await unlockController.completeVerifiedUnlock(
            startBackgroundSync: false,
          );

          _triggerBackgroundSync();

          ref.invalidate(syncEnabledProvider);
          ref.invalidate(isSyncAuthenticatedProvider);
          ref.invalidate(isSyncEncryptionReadyProvider);
          ref.invalidate(isSyncReadyProvider);
          ref.invalidate(pendingSyncCountProvider);
          ref.invalidate(hasSyncSaltProvider);

          if (mounted) {
            AppFeedback.success(context, l10n.syncEnabled);
          }
        } else {
          final technicalError = controller.lastAuthError;
          if (technicalError != null) {
            AppLogger.instance.event(
              LogEvents.syncPassphraseAuthenticationFailed,
              error: technicalError,
              stackTrace: StackTrace.current,
            );
          }
          if (mounted) {
            AppFeedback.error(context, l10n.syncError);
          }
        }
      }
    } on SyncAuthContextChanged catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncPassphraseSetupFailed,
        error: error.runtimeType,
        stackTrace: stackTrace,
      );
    } catch (e, stackTrace) {
      await controller.clearEncryptionKey();
      controller.cancelLocalAccountReset();
      if (!wasAlreadyEnabled && !resetActivationOwnsConsent) {
        try {
          await controller.setSyncEnabled(false);
        } catch (rollbackError, rollbackStackTrace) {
          AppLogger.instance.event(
            LogEvents.settingsSyncActivationRollbackFailed,
            fields: {'phase': LogValue.token('incomplete_setup')},
            error: rollbackError,
            stackTrace: rollbackStackTrace,
            localErrorDetail: true,
          );
        }
      }
      AppLogger.instance.event(
        LogEvents.syncPassphraseSetupFailed,
        error: e,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.error(context, l10n.syncError);
      }
    }
  }

  Future<String?> _resetAndStoreIdentity(
    SettingsSyncController controller,
    Uint8List salt,
  ) async {
    final authority = controller.captureAccountOperationAuthority();
    try {
      final wipe = await controller.wipeAllRemoteData(
        forIdentityReset: true,
        resetAuthority: authority,
      );
      authority.requireCurrent();
      if (!wipe.success) {
        throw StateError(wipe.error ?? 'Remote data wipe failed');
      }
      return await controller.storeCurrentEncryptionIdentity(
        salt,
        resetAuthority: authority,
      );
    } finally {
      await authority.close();
    }
  }

  Future<bool> _reconcileResetGeneration(
    BuildContext context, {
    required SettingsSyncController controller,
    required ScaffoldMessengerState messenger,
    required SettingsGenerationReauthentication reauthentication,
    required VoidCallback onResetActivation,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    final conversationRepo = ref.read(conversationRepositoryProvider);
    final localCount = await conversationRepo.countConversations();
    final cloudStats = await controller.getCloudDataStats();
    if (!mounted) return false;

    final choice = await showAppDialog<InitialSyncChoice>(
      context: context,
      barrierDismissible: false,
      builder: (context) => InitialSyncChoiceDialog(
        localConversationCount: localCount,
        cloudStats: cloudStats,
        mode: InitialSyncChoiceMode.generationReconciliation,
        keepDeviceOffered: ref.read(syncIdentityResetOfferedProvider),
      ),
    );
    if (choice == null || choice == InitialSyncChoice.cancelled) {
      return false;
    }

    if (mounted) {
      _showProgress(
        messenger,
        context,
        choice == InitialSyncChoice.deviceWins
            ? l10n.syncUploadingDeviceData
            : l10n.syncDownloadingCloudData,
        const Duration(seconds: 60),
      );
    }

    await controller.resetFailedDecryptionAttempts();
    if (choice == InitialSyncChoice.deviceWins) {
      final identityError = await _resetAndStoreIdentity(
        controller,
        reauthentication.salt,
      );
      if (identityError != null) {
        throw StateError(identityError);
      }
      await controller.clearQueue();
      await controller.clearAllSyncIds();
      await controller.enqueueAllForInitialSync();
      onResetActivation();
      await controller.completeLocalAccountReset();
      await controller.pushApiKeys();
    } else {
      await controller.applyGenerationCloudWins(reauthentication);
      await controller.setSyncEnabled(true);
      controller.markReady();
      await controller.pullApiKeysAndInvalidate();
      await controller.subscribeToRealtimeUpdates();
    }

    _triggerBackgroundSync();
    return true;
  }

  Widget _buildChangePassphraseConfirmation(
    BuildContext context,
    AppLocalizations l10n,
  ) => AlertDialog(
    scrollable: true,
    icon: Icon(AppIcons.warning, size: 48, color: context.chroma.danger),
    title: Text(l10n.changePassphrase),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(l10n.changePassphraseDescription),
        const SizedBox(height: AppSpacing.l),
        Container(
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
            children: [
              Icon(AppIcons.cloudOff, color: context.chroma.danger),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  l10n.changePassphraseWarning,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12.5,
                    color: context.chroma.danger,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: Text(l10n.cancel),
      ),
      FilledButton(
        style: AppButtonStyles.danger(context.chroma),
        onPressed: () => Navigator.pop(context, true),
        child: Text(l10n.changePassphraseConfirm),
      ),
    ],
  );

  Future<void> _signOut(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    final container = ref.container;
    final controller = container.read(settingsSyncControllerProvider);

    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.signOut),
        content: Text(l10n.signOutConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.signOut),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    // The remote revocation runs first and alone: it is the only step that can
    // fail, and everything after it destroys local state. `runGuardedAction`
    // is deliberately not used here — it returns null both when the action
    // failed AND when this screen left the tree mid-flight, and those two
    // outcomes must not share a branch. A sign-out that succeeded while the
    // user navigated away still has to finish its local cleanup, or the
    // session is revoked server-side while the app keeps a local sync queue
    // and an in-memory encryption key for an account that no longer exists.
    try {
      // `Future.sync` matters: a synchronous throw out of `signOut()` would
      // otherwise escape before `bounded` is entered, and the one structured
      // line for this outcome would never be emitted.
      await bounded(
        Future<void>.sync(controller.signOut),
        within: InteractionBudgets.network,
        onTimeout: LogEvents.authSignOutFailed,
      );
    } catch (error) {
      // `bounded` already emitted the one structured line for this outcome.
      if (mounted) {
        AppFeedback.error(context, l10n.syncError);
      }
      return;
    }

    // Past this point the remote session is gone, so the local cleanup runs
    // whether or not this screen is still mounted.
    await controller.clearSyncState();
    await clearGuestSyncKey(container.read(syncEncryptionProvider.notifier));

    _hasShownPassphrasePrompt = false;

    container.invalidate(syncEnabledProvider);
    container.invalidate(isSyncAuthenticatedProvider);
    container.invalidate(isSyncEncryptionReadyProvider);
    container.invalidate(isSyncReadyProvider);
    container.invalidate(syncUserEmailProvider);
    container.invalidate(pendingSyncCountProvider);
    container.invalidate(hasSyncSaltProvider);

    if (mounted) {
      AppFeedback.success(context, l10n.signedOut);
    }
  }

  void _triggerBackgroundSync() {
    final isLocked = ref.read(globalSyncLockProvider);
    if (isLocked) return;
    final lockNotifier = ref.read(globalSyncLockProvider.notifier);
    final container = ref.container;
    lockNotifier.state = true;

    ref
        .read(settingsSyncControllerProvider)
        .sync()
        .then((result) {
          container.invalidate(pendingSyncCountProvider);
          container.invalidate(syncQueueStatsProvider);
        })
        .catchError((e, stackTrace) {
          AppLogger.instance.event(
            LogEvents.settingsBackgroundSyncFailed,
            error: e,
            stackTrace: stackTrace,
            localErrorDetail: true,
          );
        })
        .whenComplete(() {
          lockNotifier.state = false;
        });
  }

  Future<void> _syncNow(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;

    final isLocked = ref.read(globalSyncLockProvider);
    final isSyncInProgress = ref.read(isSyncInProgressProvider);
    if (isLocked || isSyncInProgress) {
      AppFeedback.info(context, l10n.syncAlreadyRunning);
      return;
    }

    final lockNotifier = ref.read(globalSyncLockProvider.notifier);
    final container = ref.container;

    lockNotifier.state = true;
    setState(() => _isSyncing = true);
    var shouldPromptForReauthentication = false;
    SyncAccountOperationAuthority? authority;
    try {
      if (ref.read(isAnonymousSyncAccountProvider)) {
        final auth = ref.read(syncAuthProvider);
        authority = auth.captureAccountOperationAuthority();
        // A setup may already be activating this key. The tap owns the cycle.
        final setup = ref
            .read(settingsSyncControllerProvider)
            .activeAnonymousSetup;
        if (setup != null) await setup;
        authority.requireCurrent();
        final consent = await auth.readSyncEnabledRaw();
        authority.requireCurrent();
        if (!mounted) return;
        if (!guestSyncAllowed(ref)) {
          _syncErrorFeedback.show(context, ref, l10n.syncError);
          return;
        }
        if (!ref.read(isSyncReadyProvider)) return;
        if (consent == null || consent == 'false') {
          final unlock = ref.read(syncUnlockControllerProvider);
          await unlock.completeVerifiedUnlock(
            startBackgroundSync: false,
            resetFailedAttempts: false,
            authority: authority,
          );
          authority.requireCurrent();
          container.invalidate(syncEnabledProvider);
        }
      }
      final result = await container
          .read(settingsSyncControllerProvider)
          .sync(userRequested: true);

      container.invalidate(pendingSyncCountProvider);
      container.invalidate(syncQueueStatsProvider);

      final isAccountWiped =
          !result.success && result.reason == SyncStatusReason.accountWiped;
      final isReauthenticationRequired =
          !result.success &&
          result.reason == SyncStatusReason.reauthenticationRequired;
      final localizedFailure = result.reason == null
          ? null
          : localizedSyncReason(
              l10n,
              result.reason,
              pendingChanges: result.remainingPendingCount,
              repairRequiredCount: result.repairRequiredCount,
            );

      if (isAccountWiped) {
        container.invalidate(isSyncAuthenticatedProvider);
        container.invalidate(isSyncEncryptionReadyProvider);
        container.invalidate(isSyncReadyProvider);
        container.invalidate(syncEnabledProvider);
        container.invalidate(syncUserEmailProvider);
        container.invalidate(hasSyncSaltProvider);
        container.invalidate(pendingSyncCountProvider);
      }

      if (mounted) {
        if (isAccountWiped) {
          _hasShownPassphrasePrompt = false;

          await showAppDialog<void>(
            context: context,
            barrierDismissible: false,
            builder: (context) => AlertDialog(
              icon: Icon(
                AppIcons.cloudOff,
                color: context.chroma.warning,
                size: 48,
              ),
              title: Text(l10n.syncAccountWiped),
              content: Text(l10n.syncAccountWipedDescription),
              actions: [
                FilledButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(l10n.ok),
                ),
              ],
            ),
          );
        } else if (isReauthenticationRequired) {
          shouldPromptForReauthentication = true;
        } else if (result.success &&
            result.reason == SyncStatusReason.quarantinedItems) {
          _syncErrorFeedback.show(context, ref, l10n.syncQuarantinedItems);
        } else if (result.success) {
          AppFeedback.success(context, l10n.syncComplete);
        } else if (result.reason == SyncStatusReason.subscriptionRequired) {
          // Routed through the shared reason localizer so builds that sell
          // nothing get neutral server-denial copy instead of paywall copy.
          AppFeedback.warning(
            context,
            localizedSyncReason(l10n, result.reason),
          );
        } else if (result.error == SyncBlockReason.alreadyInProgress) {
          AppFeedback.info(context, l10n.syncAlreadyRunning);
        } else if (localizedFailure != null) {
          if (result.reason == SyncStatusReason.aadUpgradePreparing ||
              result.reason == SyncStatusReason.encryptionUpgradePreparing ||
              result.reason == SyncStatusReason.pendingDependencies ||
              result.reason == SyncStatusReason.pendingRetry) {
            AppFeedback.warning(context, localizedFailure);
          } else {
            _syncErrorFeedback.show(context, ref, localizedFailure);
          }
        } else {
          AppLogger.instance.event(
            LogEvents.syncManualCycleFailed,
            error:
                result.error ??
                StateError('Manual sync returned an unsuccessful result'),
            stackTrace: StackTrace.current,
          );
          _syncErrorFeedback.show(context, ref, l10n.syncError);
        }
      }
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncManualCycleFailed,
        error: e,
        stackTrace: stackTrace,
      );
      if (mounted) {
        _syncErrorFeedback.show(
          context,
          ref,
          e is SyncReasonException
              ? localizedSyncReason(l10n, e.reason)
              : l10n.syncError,
        );
      }
    } finally {
      lockNotifier.state = false;
      await authority?.close();
      if (mounted) {
        setState(() => _isSyncing = false);
      }
    }
    if (shouldPromptForReauthentication && mounted) {
      await _passphraseFlows._showPassphraseDialog(
        context,
        isNewUser: false,
        isGenerationReauthentication: true,
      );
    }
  }
}

/// The spinner snackbar shown while a long sync step runs.
void _showProgress(
  ScaffoldMessengerState messenger,
  BuildContext context,
  String text,
  Duration duration,
) {
  messenger.showSnackBar(
    SnackBar(
      content: Row(
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: context.chroma.accent,
            ),
          ),
          const SizedBox(width: AppSpacing.m),
          Text(text),
        ],
      ),
      duration: duration,
    ),
  );
}
