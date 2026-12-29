// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/paywall_copy.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/sync/sync_providers.dart';
import '../../../../../shared/widgets/async_value_view.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../../../shared/widgets/logged_detail.dart';
import '../../../data/providers/settings_sync_controller.dart';

String formatSyncDateTime(DateTime date) {
  return '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')} '
      '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
}

String localizedSyncReason(
  AppLocalizations l10n,
  SyncStatusReason? reason, {
  int pendingChanges = 0,
  int repairRequiredCount = 0,
}) {
  return switch (reason) {
    SyncStatusReason.syncing => l10n.syncing,
    SyncStatusReason.uploadingChanges => l10n.syncUploadingDeviceData,
    SyncStatusReason.downloadingChanges => l10n.syncDownloadingCloudData,
    SyncStatusReason.syncingAttachments => l10n.syncingAttachments,
    SyncStatusReason.recoveringUncertainUpload =>
      l10n.syncRecoveringUncertainUpload,
    SyncStatusReason.recoveringPreviousUploads =>
      l10n.syncRecoveringPreviousUploads,
    SyncStatusReason.complete => l10n.syncComplete,
    SyncStatusReason.pendingRetry => l10n.syncPendingRetry(pendingChanges),
    SyncStatusReason.pendingDependencies => l10n.pendingChanges(pendingChanges),
    SyncStatusReason.localRepairRequired => l10n.syncLocalFilesNeedRepair(
      repairRequiredCount,
    ),
    SyncStatusReason.networkErrorWillRetry => l10n.syncNetworkErrorWillRetry,
    SyncStatusReason.aadUpgradePreparing => l10n.syncAadUpgradePreparing,
    SyncStatusReason.encryptionUpgradePreparing =>
      l10n.syncEncryptionUpgradePreparing,
    SyncStatusReason.quarantinedItems => l10n.syncQuarantinedItems,
    SyncStatusReason.reauthenticationRequired =>
      l10n.syncReauthenticationRequired,
    SyncStatusReason.accountWiped => l10n.syncAccountWiped,
    SyncStatusReason.accountWipeHandlingFailed =>
      l10n.syncAccountWipeHandlingFailed,
    // Network failures arrive as networkErrorWillRetry, so neither account
    // check reason may tell the user to check their connection.
    SyncStatusReason.accountValidityCheckFailed =>
      l10n.syncAccountCheckUnavailable,
    SyncStatusReason.aadUpgradeBlocked => l10n.syncAadUpgradeBlocked,
    SyncStatusReason.encryptionUpgradeBlocked =>
      l10n.syncEncryptionUpgradeBlocked,
    // Builds that sell nothing must never surface paywall copy, even when the
    // server still classifies the denial as an entitlement loss.
    SyncStatusReason.subscriptionRequired =>
      PaywallCopy.showPaidFeatureReminders
          ? l10n.syncSubscriptionRequired
          : l10n.syncServerWriteDenied,
    SyncStatusReason.serverWriteDenied => l10n.syncServerWriteDenied,
    SyncStatusReason.syncCapabilityBootstrapFailed =>
      l10n.syncAccountCheckUnavailable,
    SyncStatusReason.realtimePullFailed => l10n.syncError,
    SyncStatusReason.fullSyncFailed => l10n.syncError,
    SyncStatusReason.pushFailed => l10n.syncError,
    SyncStatusReason.forceResyncFailed => l10n.syncError,
    null => l10n.syncError,
  };
}

String localizedSyncStatusReason(AppLocalizations l10n, SyncStatus status) {
  if (status.reason == null && status.state == SyncState.syncing) {
    return l10n.syncing;
  }
  final primary = localizedSyncReason(
    l10n,
    status.reason,
    pendingChanges: status.pendingChanges,
    repairRequiredCount: status.repairRequiredCount,
  );
  if (status.repairRequiredCount > 0 &&
      status.reason != SyncStatusReason.localRepairRequired) {
    return '$primary\n${l10n.syncLocalFilesNeedRepair(status.repairRequiredCount)}';
  }
  return primary;
}

/// One label for every compact sync surface, including cold-start readiness.
String syncPresentationLabel(AppLocalizations l10n, SyncStatus status) {
  if (status.state == SyncState.offline) {
    return status.pendingChanges > 0
        ? '${l10n.syncOffline} · ${l10n.pendingChanges(status.pendingChanges)}'
        : l10n.syncOffline;
  }
  return switch (status.presentationReadiness) {
    SyncPresentationReadiness.configuring => l10n.syncConfiguring,
    SyncPresentationReadiness.notConfigured => l10n.syncNotConfigured,
    SyncPresentationReadiness.encryptionSetupRequired =>
      l10n.encryptionNotConfigured,
    SyncPresentationReadiness.locked => l10n.syncLocked,
    SyncPresentationReadiness.ready => switch (status.state) {
      SyncState.disabled => l10n.syncDisabled,
      SyncState.offline =>
        status.pendingChanges > 0
            ? '${l10n.syncOffline} · ${l10n.pendingChanges(status.pendingChanges)}'
            : l10n.syncOffline,
      SyncState.syncing => l10n.syncing,
      SyncState.error =>
        status.reason == SyncStatusReason.quarantinedItems &&
                !status.isQuarantineOnly
            ? l10n.syncError
            : localizedSyncStatusReason(l10n, status),
      SyncState.idle =>
        status.pendingChanges > 0
            ? l10n.pendingChanges(status.pendingChanges)
            : l10n.allSynced,
    },
  };
}

/// Owns a manual sync error for the lifetime of its route.
class SyncErrorFeedback {
  VoidCallback? _dismiss;
  ProviderSubscription<AsyncValue<SyncStatus>>? _subscription;

  /// Replaces this route's notice and listens for a fresh completed cycle.
  void show(BuildContext context, WidgetRef ref, String message) {
    _dismiss?.call();
    _subscription?.close();
    var baseline = ref.read(syncStatusProvider).value;
    var baselineResolved = baseline != null;
    var observedCycle = false;
    _dismiss = AppFeedback.ownedError(context, message);
    _subscription = ref.listenManual(syncStatusProvider, (previous, next) {
      final status = next.asData?.value;
      if (!baselineResolved && status != null) {
        // A lazily opened status stream first replays its old snapshot. That
        // replay is not proof of recovery after this manual action.
        baseline = status;
        baselineResolved = true;
        observedCycle = status.state == SyncState.syncing;
        return;
      }
      if (status?.state == SyncState.syncing) observedCycle = true;
      final freshSuccess =
          observedCycle ||
          (status?.lastSyncTime != null &&
              status?.lastSyncTime != baseline?.lastSyncTime);
      if (freshSuccess &&
          status?.state == SyncState.idle &&
          status?.reason == SyncStatusReason.complete) {
        // Provider updates may arrive during build. The close handle is bound
        // to this banner, so a later unrelated notice cannot be removed.
        final dismiss = _dismiss;
        _dismiss = null;
        WidgetsBinding.instance.addPostFrameCallback((_) => dismiss?.call());
      }
    });
  }

  /// Stops observing sync and removes only the notice owned by this route.
  void dispose() {
    _subscription?.close();
    final dismiss = _dismiss;
    _dismiss = null;
    WidgetsBinding.instance.addPostFrameCallback((_) => dismiss?.call());
  }
}

class SyncControls extends ConsumerWidget {
  const SyncControls({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final syncStatus = ref.watch(syncPresentationStatusProvider);
    final engineBusy = ref.watch(isSyncInProgressProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(AppSpacing.m),
          decoration: BoxDecoration(
            color: context.chroma.surface,
            borderRadius: AppRadius.rM,
            border: Border.all(color: context.chroma.borderSubtle, width: 1),
          ),
          child: syncStatus.view(
            data: (status) =>
                _renderStatus(context, status, l10n, engineBusy: engineBusy),
            loading: () => Row(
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
                Text(
                  l10n.checkingSyncStatus,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    color: context.chroma.textSecondary,
                  ),
                ),
              ],
            ),
            event: LogEvents.syncHeaderStatusLoadFailed,
            degradedBecause:
                'status_card_keeps_its_compact_established_error_row',
            degradedInstead: () => Row(
              children: [
                Icon(AppIcons.error, color: context.chroma.danger, size: 18),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Text(
                    l10n.syncError,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13,
                      color: context.chroma.danger,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _renderStatus(
    BuildContext context,
    SyncStatus status,
    AppLocalizations l10n, {
    required bool engineBusy,
  }) {
    if (engineBusy && status.state == SyncState.idle) {
      return _renderIndeterminateSyncing(context, l10n);
    }

    if (status.state == SyncState.syncing) {
      String progressMessage = localizedSyncStatusReason(l10n, status);
      if (!status.isSyncingAttachments && status.pendingChanges > 0) {
        final parts = <String>[];
        if (status.pendingMessages > 0) {
          parts.add(l10n.syncProgressMessages(status.pendingMessages));
        }
        if (status.pendingConversations > 0) {
          parts.add(
            l10n.syncProgressConversations(status.pendingConversations),
          );
        }
        if (status.pendingFolders > 0) {
          parts.add(l10n.syncProgressFolders(status.pendingFolders));
        }
        if (status.pendingAttachments > 0) {
          parts.add(l10n.syncProgressAttachments(status.pendingAttachments));
        }
        if (parts.isNotEmpty) {
          progressMessage = l10n.syncProgressUploading(parts.join(', '));
        }
      }

      final totalDownloading =
          status.downloadingFolders +
          status.downloadingConversations +
          status.downloadingMessages;
      if (!status.isSyncingAttachments &&
          totalDownloading > 0 &&
          status.pendingChanges == 0) {
        final parts = <String>[];
        if (status.downloadingMessages > 0) {
          parts.add(l10n.syncProgressMessages(status.downloadingMessages));
        }
        if (status.downloadingConversations > 0) {
          parts.add(
            l10n.syncProgressConversations(status.downloadingConversations),
          );
        }
        if (status.downloadingFolders > 0) {
          parts.add(l10n.syncProgressFolders(status.downloadingFolders));
        }
        if (parts.isNotEmpty) {
          progressMessage = l10n.syncProgressDownloading(parts.join(', '));
        }
      }

      final hasAttachmentItems =
          status.isSyncingAttachments && status.syncingAttachmentsTotal > 0;
      final hasItems = status.totalItems > 0;
      final showProgress = status.isSyncingAttachments
          ? hasAttachmentItems
          : status.pendingChanges > 0 || totalDownloading > 0 || hasItems;
      final progressValue = hasAttachmentItems
          ? status.syncedAttachments / status.syncingAttachmentsTotal
          : hasItems
          ? status.calculatedProgress
          : status.progress;
      final itemsText = hasAttachmentItems
          ? '${status.syncedAttachments}/${status.syncingAttachmentsTotal}'
          : !status.isSyncingAttachments && hasItems
          ? '${status.completedItems}/${status.totalItems}'
          : null;

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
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
              Expanded(
                child: Text(
                  progressMessage,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    color: context.chroma.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.s),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: showProgress ? progressValue : null,
              backgroundColor: context.chroma.surfaceRaised,
              valueColor: AlwaysStoppedAnimation<Color>(context.chroma.accent),
              minHeight: 4,
            ),
          ),
          if (showProgress && itemsText != null) ...[
            const SizedBox(height: 4),
            Text(
              itemsText,
              style: TextStyle(
                fontFamily: 'JetBrainsMono',
                fontSize: 11,
                color: context.chroma.textTertiary,
              ),
            ),
          ],
        ],
      );
    }

    if (status.state == SyncState.disabled) {
      return Row(
        children: [
          Icon(AppIcons.cloudOff, color: context.chroma.textDisabled, size: 18),
          const SizedBox(width: AppSpacing.s),
          Expanded(child: Text(syncPresentationLabel(l10n, status))),
        ],
      );
    }

    if (status.state == SyncState.offline) {
      final offlineStatus = Row(
        children: [
          Icon(AppIcons.cloudOff, color: context.chroma.warning, size: 18),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  syncPresentationLabel(l10n, status),
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    color: context.chroma.textPrimary,
                  ),
                ),
              ],
            ),
          ),
        ],
      );
      final technicalMessage = status.message;
      return technicalMessage != null && technicalMessage.isNotEmpty
          ? LoggedDetail(
              detail: technicalMessage,
              event: LogEvents.syncHeaderOfflineStatusReportedObserved,
              sourceFailureRef: status.diagnosticFailureRef,
              reason: 'existing_offline_state',
              sourceEvent: 'sync.status.observed',
              child: offlineStatus,
            )
          : offlineStatus;
    }

    if (status.state == SyncState.error) {
      final errorMsg = status.errorMessage ?? '';
      Widget withLoggedError(Widget child) {
        return errorMsg.isEmpty
            ? child
            : LoggedDetail(
                detail: errorMsg,
                event: LogEvents.syncHeaderStatusReportedObserved,
                sourceFailureRef: status.diagnosticFailureRef,
                child: child,
              );
      }

      if (status.reason == SyncStatusReason.subscriptionRequired &&
          PaywallCopy.showPaidFeatureReminders) {
        return withLoggedError(
          Row(
            children: [
              Icon(AppIcons.lock, color: context.chroma.warning, size: 18),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  localizedSyncStatusReason(l10n, status),
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    color: context.chroma.textPrimary,
                  ),
                ),
              ),
            ],
          ),
        );
      }

      if (status.reason == SyncStatusReason.accountWiped) {
        return withLoggedError(
          Row(
            children: [
              Icon(AppIcons.error, color: context.chroma.danger, size: 18),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      l10n.syncAccountWiped,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 13,
                        color: context.chroma.textPrimary,
                      ),
                    ),
                    Text(
                      l10n.syncAccountWipedDescription,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        color: context.chroma.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      }
      return withLoggedError(
        Row(
          children: [
            Icon(AppIcons.error, color: context.chroma.danger, size: 18),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Text(
                localizedSyncStatusReason(l10n, status),
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13,
                  color: context.chroma.textPrimary,
                ),
              ),
            ),
          ],
        ),
      );
    }

    // A new engine (cold start, or an Activity recreated after Back) starts
    // idle with no time until its first cycle completes. An unknown time is
    // not "never synced", so the row then shows only the sync state.
    final lastSyncTime = status.lastSyncTime;
    final actualPending = status.pendingChanges;
    final stateText = actualPending > 0
        ? l10n.pendingChanges(actualPending)
        : l10n.allSynced;

    return Row(
      children: [
        Icon(
          actualPending > 0 ? AppIcons.cloudUpload : AppIcons.cloudDone,
          size: 18,
          color: actualPending > 0
              ? context.chroma.warning
              : context.chroma.success,
        ),
        const SizedBox(width: AppSpacing.s),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (lastSyncTime != null) ...[
                Text(
                  l10n.lastSync(formatSyncDateTime(lastSyncTime)),
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    color: context.chroma.textPrimary,
                  ),
                ),
                const SizedBox(height: 1),
              ],
              Text(
                stateText,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: lastSyncTime != null ? 12 : 13,
                  color: lastSyncTime != null
                      ? context.chroma.textTertiary
                      : context.chroma.textPrimary,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _renderIndeterminateSyncing(
    BuildContext context,
    AppLocalizations l10n,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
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
            Expanded(
              child: Text(
                l10n.syncing,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13,
                  color: context.chroma.textPrimary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.s),
        ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: LinearProgressIndicator(
            value: null,
            backgroundColor: context.chroma.surfaceRaised,
            valueColor: AlwaysStoppedAnimation<Color>(context.chroma.accent),
            minHeight: 4,
          ),
        ),
      ],
    );
  }
}
