// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart' show Uint8List, listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/page_transitions.dart';
import '../../core/config/supabase_providers.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../features/settings/presentation/providers/api_key_provider.dart';
import '../../features/settings/data/providers/settings_sync_controller.dart';
import '../../features/settings/presentation/screens/sync_settings_screen.dart';
import '../../features/settings/presentation/screens/api_key_setup_screen.dart';
import '../../features/subscription/presentation/screens/subscription_screen.dart';
import '../../features/settings/presentation/widgets/anon_email_display_dialog.dart';
import '../../features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import '../../l10n/app_localizations.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../services/subscription/subscription_providers.dart';
import '../../services/sync/sync_providers.dart';
import '../providers/connectivity_provider.dart';
import '../providers/pending_identity_action.dart';
import 'app_feedback.dart';
import 'upgrade_gate.dart';

typedef PendingIdentityActionContinuation =
    Future<void> Function(
      BuildContext context,
      WidgetRef ref,
      PendingIdentityAction action,
    );

final pendingIdentityActionClockProvider = Provider<DateTime Function()>(
  (_) => DateTime.now,
);

final pendingIdentityAuthenticatedUserIdProvider = Provider<String?>(
  (ref) => ref.watch(currentUserProvider)?.id,
);

final pendingIdentityActionContinuationProvider =
    Provider<PendingIdentityActionContinuation>(
      (_) => _continuePendingIdentityAction,
    );

Future<bool> _applyInFlightApiKey(
  WidgetRef ref,
  PendingIdentityAction action,
) async {
  final provider = action.inFlightApiKeyProvider;
  if (provider == null) return true;

  try {
    await action.applyInFlightApiKey((provider, key) {
      return ref
          .read(apiKeyNotifierProvider.notifier)
          .saveForIdentityHandoff(provider, key);
    });
    return true;
  } catch (error) {
    AppLogger.instance.event(
      LogEvents.settingsApiKeySaveFailed,
      fields: {
        'provider': LogValue.name(provider),
        'errorCode': LogValue.errorCode(
          AppErrorCode.pendingIdentityApiKeyApplyFailed,
        ),
      },
    );
    return false;
  }
}

void _logRecoveryKeyObserved(String phase) => AppLogger.instance.event(
  LogEvents.uiAnonymousSetupObserved,
  fields: {'phase': LogValue.token(phase)},
);

void _logKeyFailed(String operation, String phase) => AppLogger.instance.event(
  LogEvents.uiActionFailed,
  fields: {
    'operation': LogValue.token(operation),
    'phase': LogValue.token(phase),
    'errorCode': LogValue.errorCode(
      AppErrorCode.pendingIdentityActionResumeFailed,
    ),
  },
);

/// Installs the sync key derived from recovery words for [email].
///
/// Never throws, logs one outcome and stops silently once [context] is gone.
/// A server salt that differs from [salt] spends no unlock attempt.
Future<void> installRecoveredSyncKey(
  BuildContext context,
  WidgetRef ref, {
  required String operation,
  required String email,
  required String password,
  required Uint8List salt,
}) async {
  bool accountChanged() {
    final current = ref.read(currentUserProvider)?.email?.trim().toLowerCase();
    if (current == email.trim().toLowerCase()) return false;
    _logKeyFailed(operation, 'recovery_key_account_mismatch');
    return true;
  }

  try {
    if (accountChanged()) return;
    if (ref.read(isSyncEncryptionReadyProvider)) {
      _logRecoveryKeyObserved('recovery_key_already_present');
      return;
    }
    final settings = ref.read(settingsSyncControllerProvider);
    final accountState = await settings.getCloudAccountState();
    if (!context.mounted || accountChanged()) return;
    final expectedSalt = switch (accountState) {
      SyncCloudAccountState.current => await settings.getStoredSalt(),
      SyncCloudAccountState.reauthenticationRequired =>
        (await settings.readGenerationReauthenticationIdentity()).salt,
      _ => null,
    };
    if (!context.mounted || accountChanged()) return;
    if (expectedSalt == null) {
      if (accountState != SyncCloudAccountState.current &&
          accountState != SyncCloudAccountState.setupRequired) {
        _logRecoveryKeyObserved('recovery_key_not_applicable');
        return;
      }
      // Another device may still be waiting for its Guest decision.
      await settings.stagePendingAnonymousEncryptionSetup(
        email: email,
        password: password,
        salt: salt,
        syncChosen: true,
      );
      if (!context.mounted || accountChanged()) return;
      ref.invalidate(hasPendingAnonymousSetupProvider);
      _logRecoveryKeyObserved('recovery_key_staged');
      if (guestSyncAllowed(ref) &&
          ref.read(syncAccessProvider) &&
          ref.read(isOnlineProvider)) {
        await settings.resumePendingAnonymousEncryptionSetup();
      }
      return;
    }
    if (!listEquals(expectedSalt, salt)) {
      _logKeyFailed(operation, 'recovery_key_identity_differs');
      return;
    }

    final result = await ref
        .read(syncUnlockControllerProvider)
        .unlockAndStartSync(password);
    if (!context.mounted || accountChanged()) return;
    switch (result.status) {
      case SyncUnlockAttemptStatus.unlocked:
        _logRecoveryKeyObserved('recovery_key_installed');
      case SyncUnlockAttemptStatus.generationReconciliationRequired:
        _logRecoveryKeyObserved('recovery_key_reconciliation_required');
      case SyncUnlockAttemptStatus.encryptionNotConfigured:
        _logRecoveryKeyObserved('recovery_key_not_applicable');
      case SyncUnlockAttemptStatus.wrongPassphrase ||
          SyncUnlockAttemptStatus.lockedOut ||
          SyncUnlockAttemptStatus.verified:
        _logKeyFailed(operation, 'recovery_key_${result.status.name}');
    }
  } catch (error) {
    if (!context.mounted) return;
    AppLogger.instance.event(
      LogEvents.uiActionFailed,
      fields: {
        'operation': LogValue.token(operation),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          AppErrorCode.pendingIdentityActionResumeFailed,
        ),
      },
    );
  }
}

/// Runs [install] with the ordinary sync password prompts closed, until it
/// ends, also when the calling screen is gone by then.
Future<void> withSyncPasswordPromptsHeld(
  WidgetRef ref,
  Future<void> Function() install,
) async {
  final hold = _RecoveryPromptHold(ref, null)..claim();
  try {
    await install();
  } finally {
    hold.release();
  }
}

/// Keeps ordinary sync password prompts closed for one recovery [action], or
/// for a direct install without one.
///
/// While the action waits only the automatic settings prompt is reserved, so
/// manual controls keep working. [claim] closes the rest until [release].
final class _RecoveryPromptHold {
  _RecoveryPromptHold(WidgetRef ref, this.action)
    : _prompts = ref.read(syncUnlockPromptCoordinatorProvider.notifier),
      _reservation = ref.read(passphrasePromptReservationProvider),
      _pendingActions = ref.read(pendingIdentityActionProvider.notifier) {
    action?.whenRecoveryEnds(release);
    _reserve();
  }

  final PendingIdentityAction? action;
  final SyncUnlockPromptCoordinator _prompts;
  final PassphrasePromptReservation _reservation;
  final PendingIdentityActionNotifier _pendingActions;
  void Function()? _stopWaiting;
  bool _held = true;
  bool claimed = false;

  void _reserve() {
    if (!_held) return;
    _reservation.owner ??= this;
    // A prompt that is already open keeps its turn.
    if (identical(_reservation.owner, this)) return;
    _stopWaiting = _reservation.onRelease(_reserve);
  }

  void claim() {
    // Already released: nothing would lift the suppression again.
    if (!_held) return;
    claimed = true;
    _prompts.suppress();
  }

  void release() {
    if (!_held) return;
    _held = false;
    _stopWaiting?.call();
    _reservation.release(this);
    if (claimed && _pendingActions.isMounted) _prompts.releaseSuppression();
  }

  /// Ends the hold after its shell is gone. An unclaimed action stays with its
  /// notifier for the next shell. Riverpod rejects writes during teardown.
  void retire() => scheduleMicrotask(() {
    if (claimed) action?.clearRecoveryCredentials();
    release();
  });
}

Future<void> _continuePendingIdentityAction(
  BuildContext context,
  WidgetRef ref,
  PendingIdentityAction action,
) async {
  final anonymousAccountEmail = action.anonymousAccountEmail;
  if (action.anonymousAccountRecovery) {
    final installs = action.hasRecoveryCredentials;
    await action.applyRecoveryCredentials(
      (password, salt) => installRecoveredSyncKey(
        context,
        ref,
        operation: action.kind.name,
        email: anonymousAccountEmail ?? '',
        password: password,
        salt: salt,
      ),
    );
    if (!context.mounted) return;
    if (!action.isForAnonymousAccount(ref.read(currentUserProvider)?.email)) {
      // The key step reports its own failure.
      if (!installs) {
        _logKeyFailed(action.kind.name, 'recovery_key_account_mismatch');
      }
      return;
    }
  } else if (anonymousAccountEmail != null) {
    if (action.requiresAnonymousSyncSetup) {
      try {
        // The Guest screen and its providers retire during signup's partition
        // cutover. Provision only through the new account's controller.
        final resumed = await ref
            .read(settingsSyncControllerProvider)
            .resumePendingAnonymousEncryptionSetup();
        if (!resumed) {
          throw StateError('Anonymous setup handoff is no longer applicable');
        }
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.uiActionFailed,
          fields: {
            'operation': LogValue.name(action.kind),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.pendingIdentityActionResumeFailed,
            ),
          },
        );
        if (!context.mounted) return;
        await Navigator.of(context).push<void>(
          platformPageRoute(builder: (_) => const SyncSettingsScreen()),
        );
        return;
      }
    } else {
      // The shell resumes the staged setup when billing grants sync access.
      AppLogger.instance.event(
        LogEvents.uiAnonymousSetupObserved,
        fields: {'phase': LogValue.token('sync_deferred_for_billing')},
      );
    }
    if (!context.mounted) return;
    await AnonEmailDisplayDialog.show(context, anonymousAccountEmail);
    if (!context.mounted) return;
  }
  if (action.anonymousAccountSetupOnly || action.continuationCancelled) return;

  ref.read(resumingIdentityActionProvider.notifier).stage(action);
  if (action.kind == PendingIdentityActionKind.enableSync) return;

  // Only the presentation opened here, handed this action, may claim it.
  try {
    if (action.kind == PendingIdentityActionKind.linkSubscription) {
      await Navigator.of(context).push(
        platformPageRoute(
          builder: (_) => SubscriptionScreen(resumeAction: action),
        ),
      );
    } else {
      await UpgradeGate.show(
        context,
        feature: action.feature,
        resumeAction: action,
      );
    }
  } finally {
    ref.read(resumingIdentityActionProvider.notifier).clear(action);
  }
}

// A restart or later Pro purchase can leave only the durable setup.
final _stagedSetupProvider = FutureProvider.autoDispose
    .family<bool, LocalDataIdentity>((ref, identity) async {
      final controller = ref.read(settingsSyncControllerProvider);
      final previous = controller.activeAnonymousSetup;
      if (previous != null) {
        // A new connection, entitlement or Guest answer can arrive before
        // the old request fails. Its success still satisfies this watcher.
        try {
          return await previous;
        } catch (_) {
          // The controller reported the failure. Only the current watcher
          // may spend the new opportunity, once, on a fresh attempt.
          if (!ref.mounted ||
              ref.isPaused ||
              ref.read(localDataIdentityProvider) != identity ||
              ref.read(pendingIdentityAuthenticatedUserIdProvider) !=
                  identity.userId ||
              ref.read(localDataPartitionAccessProvider) !=
                  LocalDataPartitionAccess.ready ||
              ref.read(localDataSyncConfirmationProvider).isRequired ||
              !ref.read(isAnonymousSyncAccountProvider) ||
              !ref.read(syncAccessProvider) ||
              !ref.read(isOnlineProvider)) {
            rethrow;
          }
        }
      }
      return controller.resumePendingAnonymousEncryptionSetup();
    }, retry: (_, _) => null);

/// Resumes identity-dependent UI work after the account partition is ready.
class PendingIdentityActionResumer extends ConsumerStatefulWidget {
  const PendingIdentityActionResumer({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<PendingIdentityActionResumer> createState() =>
      _PendingIdentityActionResumerState();
}

class _PendingIdentityActionResumerState
    extends ConsumerState<PendingIdentityActionResumer>
    with WidgetsBindingObserver {
  PendingIdentityAction? _scheduledAction;
  LocalDataIdentity? _setupHandoff;
  _RecoveryPromptHold? _recoveryHold;
  final _guestChoice = ValueNotifier<GuestChoiceOutcome?>(null);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // The offer below reports while building, so rebuild after that frame.
    _guestChoice.addListener(
      () => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      }),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _recoveryHold?.retire();
    _guestChoice.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) return;
    final identity = ref.read(localDataIdentityProvider);
    final setup = _stagedSetupProvider(identity);
    if (_setupHandoff == identity) {
      // Recheck the same eligibility gates as a reconnect.
      setState(() => _setupHandoff = null);
    } else if (ref.exists(setup) && ref.read(setup).hasError) {
      ref.invalidate(setup);
    }
  }

  bool _needsSetup(PendingIdentityAction action) =>
      action.anonymousAccountEmail != null && action.requiresAnonymousSyncSetup;

  bool _guestChoiceOpen(PendingIdentityAction action, LocalDataIdentity id) =>
      action.waitsForGuestChoice(id)
      ? _guestChoice.value?.identity != id
      : _needsSetup(action) && !_canResume(id);

  bool _canResume(LocalDataIdentity id) =>
      _guestChoice.value == (identity: id, failed: false) &&
      !ref.read(localDataSyncConfirmationProvider).isRequired;

  void _watchStagedSetup(LocalDataIdentity identity) {
    if (ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready &&
        _canResume(identity) &&
        ref.watch(isAnonymousSyncAccountProvider) &&
        ref.watch(syncAccessProvider) &&
        ref.watch(isOnlineProvider)) {
      if (_setupHandoff != identity) ref.watch(_stagedSetupProvider(identity));
    } else {
      // Losing connectivity or entitlement re-arms a failed handoff.
      _setupHandoff = null;
    }
  }

  void _updateRecoveryHold(PendingIdentityAction? waiting) {
    final hold = _recoveryHold;
    if (identical(hold?.action, waiting)) return;
    if (waiting == null && hold!.claimed) return;
    // A claimed hold ends with its own attempt.
    if (hold?.claimed == false) hold!.release();
    _recoveryHold = waiting == null ? null : _RecoveryPromptHold(ref, waiting);
  }

  /// Whether [claimed] may go on. A recovery leaves nothing, neither its API key
  /// nor its purchase, to another account that signed in meanwhile.
  bool _beginHandoff(PendingIdentityAction claimed, LocalDataIdentity id) {
    if (_needsSetup(claimed)) _setupHandoff = id;
    if (!claimed.anonymousAccountRecovery) return true;
    _recoveryHold?.claim();
    if (!claimed.isForAnonymousAccount(ref.read(currentUserProvider)?.email)) {
      claimed.clearInFlightApiKey();
      claimed.clearRecoveryCredentials();
      _logKeyFailed(claimed.kind.name, 'recovery_key_account_mismatch');
      return false;
    }
    if (_guestChoice.value?.failed == true) {
      claimed.clearRecoveryCredentials();
      _logKeyFailed(claimed.kind.name, 'recovery_key_guest_choice_failed');
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final action = ref.watch(pendingIdentityActionProvider);
    final access = ref.watch(localDataPartitionAccessProvider);
    final identity = ref.watch(localDataIdentityProvider);
    ref.watch(pendingIdentityAuthenticatedUserIdProvider);
    ref.watch(localDataSyncConfirmationProvider);
    if (action == null) _watchStagedSetup(identity);
    final waits = action?.waitsForGuestChoice(identity) ?? false;
    _updateRecoveryHold(waits ? action : null);

    if (action != null &&
        access == LocalDataPartitionAccess.ready &&
        identity.isAuthenticated &&
        identity != action.requestedFromIdentity &&
        !_guestChoiceOpen(action, identity) &&
        !identical(_scheduledAction, action)) {
      _scheduledAction = action;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        final currentIdentity = ref.read(localDataIdentityProvider);
        if (_guestChoiceOpen(action, currentIdentity)) {
          if (identical(_scheduledAction, action)) _scheduledAction = null;
          return;
        }
        final claimed = ref
            .read(pendingIdentityActionProvider.notifier)
            .takeForResume(
              action: action,
              currentIdentity: currentIdentity,
              authenticatedUserId: ref.read(
                pendingIdentityAuthenticatedUserIdProvider,
              ),
              now: ref.read(pendingIdentityActionClockProvider)(),
            );
        if (claimed == null) {
          if (identical(_scheduledAction, action)) _scheduledAction = null;
          return;
        }
        if (!_beginHandoff(claimed, currentIdentity)) return;
        final apiKeyProvider = claimed.inFlightApiKeyProvider;
        final applied = await _applyInFlightApiKey(ref, claimed);
        if (!applied || !context.mounted) claimed.clearRecoveryCredentials();
        if (!context.mounted) return;
        if (!applied) {
          final l10n = AppLocalizations.of(context)!;
          AppFeedback.show(
            context,
            message: l10n.pendingIdentityApiKeyMoveFailed,
            level: FeedbackLevel.warning,
            actionLabel: l10n.openApiKeys,
            onAction: () {
              if (!context.mounted || apiKeyProvider == null) return;
              Navigator.of(context).push(
                platformPageRoute(
                  builder: (_) => ApiKeySetupScreen(provider: apiKeyProvider),
                ),
              );
            },
          );
          return;
        }
        try {
          if (currentIdentity != ref.read(localDataIdentityProvider)) return;
          if (_guestChoiceOpen(claimed, currentIdentity)) return;
          await ref.read(pendingIdentityActionContinuationProvider)(
            context,
            ref,
            claimed,
          );
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.uiActionFailed,
            fields: {
              'operation': LogValue.name(claimed.kind),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                AppErrorCode.pendingIdentityActionResumeFailed,
              ),
            },
          );
          if (!context.mounted) return;
          final l10n = AppLocalizations.of(context)!;
          final billing = claimed.kind != PendingIdentityActionKind.enableSync;
          // The continuation may have reached the store. Offer a review
          // destination, never automatically replay a possibly completed buy.
          AppFeedback.show(
            context,
            message: switch (claimed.kind) {
              PendingIdentityActionKind.purchase ||
              PendingIdentityActionKind.desktopPurchase ||
              PendingIdentityActionKind.startTrial => l10n.purchaseFailed,
              PendingIdentityActionKind.linkSubscription =>
                l10n.failedToLinkSubscription,
              PendingIdentityActionKind.restorePurchases => l10n.unknownError,
              PendingIdentityActionKind.enableSync => l10n.syncError,
            },
            level: FeedbackLevel.error,
            actionLabel: billing ? l10n.subscription : l10n.syncSettings,
            onAction: () {
              if (!context.mounted) return;
              Navigator.of(context).push<void>(
                platformPageRoute(
                  builder: (_) => billing
                      ? const SubscriptionScreen()
                      : const SyncSettingsScreen(),
                ),
              );
            },
          );
        } finally {
          claimed.clearRecoveryCredentials();
        }
      });
    }

    return GuestChoiceScope(outcome: _guestChoice, child: widget.child);
  }
}
