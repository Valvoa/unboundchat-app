// SPDX-License-Identifier: MIT
// ignore_for_file: use_build_context_synchronously

part of 'sync_settings_screen.dart';

final class _SyncSettingsPassphraseFlows {
  const _SyncSettingsPassphraseFlows(this._screen);

  final _SyncSettingsScreenState _screen;

  bool get mounted => _screen.mounted;
  WidgetRef get ref => _screen.ref;

  Future<void> _showPassphraseDialog(
    BuildContext context, {
    required bool isNewUser,
    bool isPendingIdentityRetry = false,
    bool isGenerationReauthentication = false,
    String? errorMessage,
    int? remainingAttempts,
    bool Function()? isBindingCurrent,
  }) async {
    final l10n = AppLocalizations.of(context)!;

    final controller = ref.read(settingsSyncControllerProvider);
    // A prompt opened for one account must not act for the next one.
    bool bindingLost() {
      if (isBindingCurrent?.call() ?? true) return false;
      controller.cancelLocalAccountReset();
      if (mounted) AppFeedback.error(context, l10n.syncError);
      return true;
    }

    final wasAlreadyEnabled = await controller.isSyncEnabled();

    bool isLockedOut = false;
    int? attemptsRemaining = remainingAttempts;
    if (!isNewUser) {
      isLockedOut = await controller.isLockedOut();
      if (attemptsRemaining == null) {
        final failedAttempts = await controller.getFailedDecryptionAttempts();
        attemptsRemaining = controller.maxDecryptionAttempts - failedAttempts;
      }
    }

    if (!mounted) {
      controller.cancelLocalAccountReset();
      return;
    }
    if (bindingLost()) return;

    final prompts = ref.read(syncUnlockPromptCoordinatorProvider.notifier);
    if (!prompts.claim()) return;
    final PassphraseDialogResult? result;
    try {
      result = await showAppDialog<PassphraseDialogResult>(
        context: context,
        barrierDismissible: false,
        builder: (context) => SyncPassphraseDialog(
          isNewUser: isNewUser,
          isPendingIdentityRetry: isPendingIdentityRetry,
          isLockedOut: isLockedOut,
          remainingAttempts: attemptsRemaining,
          // The limit only matters next to a count.
          maxAttempts: attemptsRemaining == null || isLockedOut
              ? null
              : controller.maxDecryptionAttempts,
          errorMessage: errorMessage,
          identityResetOffered: ref.read(syncIdentityResetOfferedProvider),
        ),
      );
    } finally {
      prompts.releaseClaim();
    }
    if (result == null || result.passphrase == null) {
      controller.cancelLocalAccountReset();
      if (result?.forgotPassphrase == true && mounted) {
        await _handleForgotPassphrase(context);
        return;
      }
      return;
    }

    final passphrase = result.passphrase!;
    if (!isNewUser && await controller.isLockedOut()) {
      if (mounted) {
        await _showPassphraseDialog(
          context,
          isNewUser: false,
          isGenerationReauthentication: isGenerationReauthentication,
          remainingAttempts: 0,
          isBindingCurrent: isBindingCurrent,
        );
      }
      return;
    }

    if (!mounted) {
      controller.cancelLocalAccountReset();
      return;
    }
    if (bindingLost()) return;

    await _screen._applyPassphrase(
      context,
      l10n: l10n,
      controller: controller,
      passphrase: passphrase,
      wasAlreadyEnabled: wasAlreadyEnabled,
      isNewUser: isNewUser,
      isPendingIdentityRetry: isPendingIdentityRetry,
      isGenerationReauthentication: isGenerationReauthentication,
    );
  }

  Future<void> _handleForgotPassphrase(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    final messenger = ScaffoldMessenger.of(context);
    final controller = ref.read(settingsSyncControllerProvider);
    if (!ref.read(syncIdentityResetOfferedProvider)) {
      await showPassphraseResetPausedDialog(
        context,
        entry: SyncResetPauseEntry.forgot,
      );
      return;
    }

    if (mounted) {
      _showProgress(
        messenger,
        context,
        l10n.wipingCloudData,
        InteractionBudgets.longOperation,
      );
    }

    late final SettingsWipeRemoteResult result;
    try {
      result = await controller
          .wipeAllRemoteData(forIdentityReset: true)
          .timeout(InteractionBudgets.longOperation);
    } on TimeoutException catch (error, stackTrace) {
      controller.cancelLocalAccountReset();
      AppLogger.instance.event(
        LogEvents.syncRemoteWipeTimedOut,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.warning(context, l10n.syncWipeOutcomeUnknown);
      }
      return;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncRemoteWipeFailed,
        fields: failureReasonFields(
          error,
          fallbackCode: AppErrorCode.syncCloudReadFailed,
        ),
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.warning(context, l10n.syncWipeOutcomeUnknown);
      }
      return;
    }

    if (!result.success) {
      // SyncAuthService, or the controller for a refusal, owns the diagnostic.
      if (mounted) {
        if (result.refusedBeforeWipe case final refusal?) {
          AppFeedback.warning(context, switch (refusal) {
            SettingsWipeRefusal.notEntitled => localizedSyncReason(
              l10n,
              SyncStatusReason.subscriptionRequired,
            ),
            SettingsWipeRefusal.entitlementCheckFailed =>
              l10n.syncAccountCheckFailed,
            SettingsWipeRefusal.identityResetPaused =>
              l10n.syncWipeCloudPausedTitle,
          });
        } else if (result.outcomeUnknown) {
          AppFeedback.warning(context, l10n.syncWipeOutcomeUnknown);
        } else {
          AppFeedback.error(
            context,
            result.errorCode == AppErrorCode.syncAuthSessionRejected ||
                    result.errorCode ==
                        AppErrorCode.syncAuthenticatedSessionMissing
                ? l10n.syncReauthenticationRequired
                : l10n.syncCloudWipeFailed,
          );
        }
      }
      return;
    }

    await controller.clearEncryptionKey();
    if (!mounted) {
      controller.cancelLocalAccountReset();
      return;
    }
    AppFeedback.success(context, l10n.cloudDataWiped);

    await Future.delayed(const Duration(milliseconds: 500));
    if (!mounted) {
      controller.cancelLocalAccountReset();
      return;
    }
    await _showPassphraseDialog(context, isNewUser: true);
  }

  Future<void> _showChangePassphraseDialog(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    if (!ref.read(syncIdentityResetOfferedProvider)) {
      await showChangePassphrasePausedDialog(context);
      return;
    }

    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) =>
          _screen._buildChangePassphraseConfirmation(context, l10n),
    );

    if (confirmed != true || !mounted) return;
    await _handleForgotPassphrase(context);
  }

  Future<void> _autoPromptForPassphrase(
    BuildContext context,
    bool Function() admitted,
    VoidCallback commit,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final controller = ref.read(settingsSyncControllerProvider);
    final hasPendingIdentity = await controller.hasPendingEncryptionIdentity();
    if (!admitted()) return;
    if (hasPendingIdentity) {
      commit();
      AppFeedback.info(context, l10n.enterPassphraseDescription);
      await Future.delayed(const Duration(milliseconds: 500));
      if (!mounted) return;
      await _showPassphraseDialog(
        context,
        isNewUser: true,
        isPendingIdentityRetry: true,
      );
      return;
    }

    final accountState = await controller.getCloudAccountState();
    if (!admitted()) return;
    if (accountState != SyncCloudAccountState.current) commit();
    switch (accountState) {
      case SyncCloudAccountState.accountWiped:
        await controller.handleCloudAccountWiped();
        return;
      case SyncCloudAccountState.current:
        break;
      case SyncCloudAccountState.reauthenticationRequired:
        if (!mounted) return;
        AppFeedback.info(context, l10n.enterPassphraseDescription);
        await Future.delayed(const Duration(milliseconds: 500));
        if (!mounted) return;
        await _showPassphraseDialog(
          context,
          isNewUser: false,
          isGenerationReauthentication: true,
        );
        return;
      case SyncCloudAccountState.ownedResetPending:
        if (!mounted) return;
        await _showPassphraseDialog(context, isNewUser: true);
        return;
      case SyncCloudAccountState.setupRequired:
      case SyncCloudAccountState.unauthenticated:
        return;
    }

    final salt = await controller.getStoredSalt();
    final isNewUser = salt == null;

    if (!admitted()) return;
    commit();

    AppFeedback.info(context, l10n.enterPassphraseDescription);

    await Future.delayed(const Duration(milliseconds: 500));
    if (!mounted) return;
    await _showPassphraseDialog(context, isNewUser: isNewUser);
  }
}
