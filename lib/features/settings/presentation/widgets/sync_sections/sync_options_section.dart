// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/errors/exceptions.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/sync/sync_providers.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../data/providers/settings_sync_controller.dart';
import '../../../data/providers/settings_privacy_controller.dart';
import 'sync_status_header.dart';
import '../settings_card.dart';
import '../sync_reset_paused_dialog.dart';
import '../settings_row.dart';
import '../settings_tag.dart';

class SyncOptionsSection extends ConsumerStatefulWidget {
  final VoidCallback onConflictsTap;
  final ValueChanged<bool> onSyncingChanged;
  final VoidCallback onWipeCleanup;

  const SyncOptionsSection({
    super.key,
    required this.onConflictsTap,
    required this.onSyncingChanged,
    required this.onWipeCleanup,
  });

  @override
  ConsumerState<SyncOptionsSection> createState() => _SyncOptionsSectionState();
}

class _SyncOptionsSectionState extends ConsumerState<SyncOptionsSection> {
  final _syncErrorFeedback = SyncErrorFeedback();
  bool _isRetryingFailed = false;

  @override
  void dispose() {
    _syncErrorFeedback.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final conflictCount = ref.watch(conflictCountProvider);
    final queueStats = ref.watch(syncQueueStatsProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsCard(
          children: [
            SettingsRow(
              icon: AppIcons.warningAmber,
              title: l10n.syncConflicts,
              subtitle: conflictCount.when(
                data: (count) =>
                    count > 0 ? l10n.conflictsFound(count) : l10n.noConflicts,
                loading: () => '...',
                error: (error, stack) {
                  AppLogger.instance.event(
                    LogEvents.syncConflictCountLoadFailed,
                    fields: asyncReadFailureFields(error),
                    error: error,
                    stackTrace: stack,
                  );
                  return l10n.couldNotLoadThisSection;
                },
              ),
              trailing: conflictCount.maybeWhen(
                data: (count) => count > 0 ? SettingsTag('$count') : null,
                orElse: () => null,
              ),
              onTap: widget.onConflictsTap,
            ),
            ...queueStats.when(
              data: (stats) => stats.failedCount == 0
                  ? const <Widget>[]
                  : <Widget>[
                      SettingsRow(
                        icon: AppIcons.warningAmber,
                        iconColor: context.chroma.warning,
                        title: l10n.failed,
                        subtitle: l10n.pendingChanges(stats.failedCount),
                        rightText: _isRetryingFailed ? null : l10n.retry,
                        trailing: _isRetryingFailed
                            ? const SizedBox.square(
                                dimension: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : null,
                        showChevron: false,
                        onTap: _isRetryingFailed
                            ? null
                            : _retryFailedOperations,
                        semanticLabel:
                            '${l10n.failed}. '
                            '${l10n.pendingChanges(stats.failedCount)}. '
                            '${l10n.retry}',
                      ),
                    ],
              loading: () => const <Widget>[],
              error: (error, stack) {
                AppLogger.instance.event(
                  LogEvents.syncQueueStatsLoadFailed,
                  fields: asyncReadFailureFields(error),
                  error: error,
                  stackTrace: stack,
                );
                return <Widget>[
                  SettingsRow(
                    icon: AppIcons.warningAmber,
                    iconColor: context.chroma.warning,
                    title: l10n.failed,
                    subtitle: l10n.couldNotLoadThisSection,
                    showChevron: false,
                  ),
                ];
              },
            ),
            SettingsRow(
              icon: AppIcons.refresh,
              title: l10n.forceResync,
              subtitle: l10n.forceResyncDescription,
              onTap: _showForceResyncDialog,
            ),
          ],
        ),
        SectionHeader(label: l10n.dangerZone),
        SettingsCard(
          children: [
            SettingsRow(
              icon: AppIcons.cloudOff,
              iconColor: context.chroma.danger,
              titleColor: context.chroma.danger,
              title: l10n.wipeCloudData,
              subtitle: l10n.wipeCloudDataDescription,
              showChevron: false,
              onTap: ref.watch(settingsPrivacyControllerProvider)
                  ? null
                  : _showWipeCloudDataDialog,
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _retryFailedOperations() async {
    if (_isRetryingFailed) return;
    final l10n = AppLocalizations.of(context)!;
    final container = ProviderScope.containerOf(context, listen: false);

    setState(() => _isRetryingFailed = true);
    widget.onSyncingChanged(true);
    try {
      final result = await container
          .read(settingsSyncControllerProvider)
          .retryFailedOperations();
      container.invalidate(pendingSyncCountProvider);
      container.invalidate(syncQueueStatsProvider);
      if (!mounted) return;

      if (result.success) {
        AppFeedback.success(context, l10n.syncComplete);
      } else if (result.reason == SyncStatusReason.pendingRetry) {
        AppFeedback.warning(
          context,
          l10n.syncPendingRetry(result.remainingPendingCount),
        );
      } else {
        _syncErrorFeedback.show(
          context,
          ref,
          localizedSyncReason(
            l10n,
            result.reason,
            pendingChanges: result.remainingPendingCount,
            repairRequiredCount: result.repairRequiredCount,
          ),
        );
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncManualCycleFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        _syncErrorFeedback.show(
          context,
          ref,
          error is SyncReasonException
              ? localizedSyncReason(l10n, error.reason)
              : l10n.syncError,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isRetryingFailed = false);
        widget.onSyncingChanged(false);
      }
    }
  }

  Future<void> _showForceResyncDialog() async {
    final l10n = AppLocalizations.of(context)!;
    final container = ProviderScope.containerOf(context, listen: false);

    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        icon: Icon(
          AppIcons.warningAmber,
          color: context.chroma.warning,
          size: 48,
        ),
        title: Text(l10n.forceResync),
        content: Text(l10n.forceResyncWarning),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.forceResync),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      widget.onSyncingChanged(true);
      try {
        final result = await container
            .read(settingsSyncControllerProvider)
            .forceResync();
        container.invalidate(pendingSyncCountProvider);
        container.invalidate(syncQueueStatsProvider);
        if (mounted) {
          if (result.success) {
            AppFeedback.success(context, l10n.syncComplete);
          } else if (result.reason == SyncStatusReason.pendingRetry) {
            AppFeedback.warning(
              context,
              l10n.syncPendingRetry(result.remainingPendingCount),
            );
          } else {
            _syncErrorFeedback.show(
              context,
              ref,
              localizedSyncReason(
                l10n,
                result.reason,
                pendingChanges: result.remainingPendingCount,
                repairRequiredCount: result.repairRequiredCount,
              ),
            );
          }
        }
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.syncManualCycleFailed,
          error: error,
          stackTrace: stackTrace,
        );
        if (mounted) {
          _syncErrorFeedback.show(
            context,
            ref,
            error is SyncReasonException
                ? localizedSyncReason(l10n, error.reason)
                : l10n.syncError,
          );
        }
      } finally {
        if (mounted) widget.onSyncingChanged(false);
      }
    }
  }

  Future<void> _showWipeCloudDataDialog() async {
    final l10n = AppLocalizations.of(context)!;
    final container = ProviderScope.containerOf(context, listen: false);
    if (!container.read(syncIdentityResetOfferedProvider)) {
      await showWipeCloudPausedDialog(context);
      return;
    }

    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        icon: Icon(
          AppIcons.deleteForever,
          color: context.chroma.danger,
          size: 48,
        ),
        title: Text(l10n.wipeCloudData),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.wipeCloudDataConfirmation),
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
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _DialogWarningRow(
                    icon: AppIcons.warning,
                    text: l10n.wipeCloudWarning1,
                    tone: context.chroma.danger,
                    bold: true,
                  ),
                  const SizedBox(height: AppSpacing.s),
                  _DialogWarningRow(
                    icon: AppIcons.devices,
                    text: l10n.wipeCloudWarning2,
                    tone: context.chroma.danger,
                  ),
                  const SizedBox(height: AppSpacing.s),
                  _DialogWarningRow(
                    icon: AppIcons.smartphone,
                    text: l10n.wipeCloudWarning3,
                    tone: context.chroma.success,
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
            child: Text(l10n.wipeAndSignOut),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    final controller = container.read(
      settingsPrivacyControllerProvider.notifier,
    );

    final messenger = ScaffoldMessenger.of(context);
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
            Text(l10n.wipingCloudData),
          ],
        ),
        duration: const Duration(seconds: 30),
      ),
    );

    late final SettingsWipeRemoteResult result;
    try {
      result = await Future<SettingsWipeRemoteResult>.sync(
        controller.wipeCloudData,
      );
    } on Object {
      // The account controller owns diagnostics for the complete operation.
      if (mounted) {
        AppFeedback.warning(context, l10n.syncWipeOutcomeUnknown);
      }
      return;
    }

    if (!result.success) {
      if (mounted) {
        if (result.outcomeUnknown) {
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

    if (!mounted) return;
    widget.onWipeCleanup();
    container.read(passphrasePromptShownProvider.notifier).state = true;

    container.invalidate(syncEnabledProvider);
    container.invalidate(isSyncAuthenticatedProvider);
    container.invalidate(isSyncEncryptionReadyProvider);
    container.invalidate(isSyncReadyProvider);
    container.invalidate(syncUserEmailProvider);
    container.invalidate(pendingSyncCountProvider);
    container.invalidate(hasSyncSaltProvider);

    if (mounted) {
      AppFeedback.success(context, l10n.cloudDataWipedAndSignedOut);
    }
  }
}

class _DialogWarningRow extends StatelessWidget {
  final IconData icon;
  final String text;
  final Color tone;
  final bool bold;

  const _DialogWarningRow({
    required this.icon,
    required this.text,
    required this.tone,
    this.bold = false,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, color: tone, size: 18),
        const SizedBox(width: AppSpacing.s),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 12.5,
              color: tone,
              fontWeight: bold ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ],
    );
  }
}
