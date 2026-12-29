// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/errors/exceptions.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../core/config/interaction_budgets.dart';
import '../../../../../shared/utils/guarded_action.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/page_transitions.dart';
import '../../../../../core/config/platform_ui.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../../core/local_data/local_data_identity.dart';
import '../../../../../services/retention/chat_retention_provider.dart';
import '../../../../../services/subscription/premium_features.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../../../shared/widgets/sync_locked_banner.dart';
import '../../../../settings/data/providers/budget_provider.dart';
import '../../../data/providers/settings_service_providers.dart';
import '../../screens/backup_settings_screen.dart';
import '../../screens/log_settings_screen.dart';
import '../../screens/stats_screen.dart';
import '../../screens/sync_settings_screen.dart';
import '../budget_settings_sheet.dart';
import '../premium_gated_row.dart';
import '../legacy_guest_workspace_offer.dart';
import '../settings_card.dart';
import '../download_location_controls.dart';
import '../settings_row.dart';
import '../settings_toggle_row.dart';
import '../../../../subscription/presentation/widgets/subscription_widgets.dart'
    show StatusPill, StatusTone;
import '../../../../../core/navigation/app_routes.dart';

/// Mobile-shell wrapper for the "Data" section: chat retention, sync,
/// backup, usage stats (premium), budget, and the dev-mode-gated debug
/// log row.
class DataSection extends StatelessWidget {
  final bool isDevMode;
  const DataSection({super.key, required this.isDevMode});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.data),
        SettingsCard(children: dataSectionTiles(isDevMode: isDevMode)),
      ],
    );
  }
}

/// Tile list for the Data section. The debug-log row is gated by
/// [isDevMode] inside this function so both shells share the conditional.
List<Widget> dataSectionTiles({required bool isDevMode}) {
  return [
    const _ChatRetentionTile(),
    const _SyncSettingsTile(),
    const _BackupRestoreTile(),
    if (PlatformUI.isDesktop || defaultTargetPlatform == TargetPlatform.android)
      const DownloadLocationControls(),
    const _LegacyGuestWorkspaceTile(),
    const _AgentMemoriesTile(),
    const _UsageStatsTile(),
    const _BudgetSettingsTile(),
    if (isDevMode) const _DebugLogTile(),
  ];
}

class _SyncSettingsTile extends ConsumerWidget {
  const _SyncSettingsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final unlockState = ref.watch(syncUnlockStateProvider);
    final locked = unlockState.isUnlockRequired;
    return SettingsRow(
      icon: AppIcons.cloudSyncOutlined,
      title: l10n.syncSettings,
      subtitle: locked
          ? unlockState.reason ==
                    SyncUnlockReason.remoteGenerationReauthenticationRequired
                ? l10n.syncReauthenticationRequired
                : l10n.syncLockedDescription
          : l10n.syncSettingsSubtitle,
      trailing: locked
          ? StatusPill(label: l10n.syncLocked, tone: StatusTone.amber)
          : null,
      onTap: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const SyncSettingsScreen()),
      ),
    );
  }
}

class _LegacyGuestWorkspaceTile extends ConsumerWidget {
  const _LegacyGuestWorkspaceTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final identity = ref.watch(localDataIdentityProvider);
    if (!identity.isAuthenticated) return const SizedBox.shrink();

    final l10n = AppLocalizations.of(context)!;
    final detection = ref.watch(legacyGuestWorkspaceDetectionProvider);
    final subtitle = detection.when(
      loading: () => l10n.loading,
      error: (error, _) {
        AppLogger.instance.event(
          LogEvents.uiSectionUnavailable,
          fields: {
            'entityKind': LogValue.token('data_section'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );
        return l10n.couldNotLoadThisSection;
      },
      data: (value) {
        if (!value.hasLegacyData) return l10n.legacyGuestWorkspaceNone;
        if (value.choice == LegacyGuestWorkspaceChoice.importCompleted ||
            value.choice ==
                LegacyGuestWorkspaceChoice.automaticImportCompleted) {
          return l10n.legacyGuestWorkspaceImported;
        }
        return l10n.legacyGuestWorkspaceSummary(value.rowCount);
      },
    );

    return SettingsRow(
      icon: AppIcons.driveFileMove,
      title: l10n.legacyGuestWorkspaceTitle,
      subtitle: subtitle,
      onTap: detection.hasValue
          ? () => showLegacyGuestWorkspaceDetails(
              context: context,
              ref: ref,
              detection: detection.value,
            )
          : null,
    );
  }
}

class _BackupRestoreTile extends StatelessWidget {
  const _BackupRestoreTile();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.backupOutlined,
      title: l10n.backupAndRestore,
      subtitle: l10n.backupAndRestoreSubtitle,
      onTap: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const BackupSettingsScreen()),
      ),
    );
  }
}

class _AgentMemoriesTile extends StatelessWidget {
  const _AgentMemoriesTile();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.memory,
      title: l10n.agentMemoryTitle,
      subtitle: l10n.agentMemorySettingsSubtitle,
      onTap: () => context.pushRoute(const AssistantHubRoute(tab: 'memories')),
    );
  }
}

class _UsageStatsTile extends StatelessWidget {
  const _UsageStatsTile();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return PremiumGatedRow(
      feature: PremiumFeature.usageStats,
      icon: AppIcons.analyticsOutlined,
      title: l10n.usageStatistics,
      subtitle: l10n.viewYourChatAnalytics,
      onTapWhenUnlocked: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const StatsScreen()),
      ),
    );
  }
}

class _ChatRetentionTile extends ConsumerWidget {
  const _ChatRetentionTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(chatRetentionSettingsProvider);
    final l10n = AppLocalizations.of(context)!;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SettingsToggleRow(
          icon: AppIcons.autoDeleteOutlined,
          title: l10n.autoDeleteEmptyChats,
          subtitle: l10n.autoDeleteEmptyChatsDescription,
          value: settings.enabled,
          onChanged: (value) async {
            final notifier = ref.read(chatRetentionSettingsProvider.notifier);
            final cue = ref.read(audioCueServiceProvider);
            await runGuardedAction<void>(
              context,
              event: LogEvents.storageChatRetentionFailed,
              within: InteractionBudgets.storage,
              failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
              action: () => notifier.setEnabled(value),
            );
            if (context.mounted) await cue.playToggle();
          },
        ),
        if (settings.enabled) ...[
          SettingsRow(
            icon: AppIcons.hourglass,
            title: l10n.retentionPeriod,
            subtitle: _periodName(context, settings.period),
            onTap: () => _showPeriodPicker(context, ref, settings),
          ),
          SettingsToggleRow(
            icon: AppIcons.starOutline,
            title: l10n.excludeBookmarked,
            subtitle: l10n.excludeBookmarkedDescription,
            value: settings.excludeBookmarked,
            onChanged: (value) async {
              final notifier = ref.read(chatRetentionSettingsProvider.notifier);
              final cue = ref.read(audioCueServiceProvider);
              await runGuardedAction<void>(
                context,
                event: LogEvents.storageChatRetentionFailed,
                within: InteractionBudgets.storage,
                failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
                action: () => notifier.setExcludeBookmarked(value),
              );
              if (context.mounted) await cue.playToggle();
            },
          ),
          SettingsRow(
            icon: AppIcons.cleaningServicesOutlined,
            title: l10n.cleanUpNow,
            showChevron: false,
            onTap: () => _showCleanUp(context, ref, settings),
          ),
        ],
      ],
    );
  }

  String _periodName(BuildContext context, ChatRetentionPeriod p) {
    final l10n = AppLocalizations.of(context)!;
    switch (p) {
      case ChatRetentionPeriod.twentyFourHours:
        return l10n.retentionPeriod24Hours;
      case ChatRetentionPeriod.sevenDays:
        return l10n.retentionPeriod7Days;
      case ChatRetentionPeriod.thirtyDays:
        return l10n.retentionPeriod30Days;
      case ChatRetentionPeriod.ninetyDays:
        return l10n.retentionPeriod90Days;
      case ChatRetentionPeriod.oneYear:
        return l10n.retentionPeriod1Year;
    }
  }

  IconData _periodIcon(ChatRetentionPeriod p) {
    switch (p) {
      case ChatRetentionPeriod.twentyFourHours:
        return AppIcons.hourglass;
      case ChatRetentionPeriod.sevenDays:
        return AppIcons.calendarViewWeek;
      case ChatRetentionPeriod.thirtyDays:
        return AppIcons.calendarMonth;
      case ChatRetentionPeriod.ninetyDays:
        return AppIcons.calendarToday;
      case ChatRetentionPeriod.oneYear:
        return AppIcons.calendarViewMonth;
    }
  }

  void _showPeriodPicker(
    BuildContext context,
    WidgetRef ref,
    ChatRetentionSettings settings,
  ) {
    final l10n = AppLocalizations.of(context)!;
    showAppSheet(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                l10n.selectRetentionPeriod,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                l10n.deleteEmptyChatsOlderThan,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: context.chroma.textTertiary,
                ),
              ),
            ),
            const SizedBox(height: 8),
            ...ChatRetentionPeriod.values.map(
              (period) => ListTile(
                leading: Icon(
                  _periodIcon(period),
                  color: settings.period == period
                      ? context.chroma.accent
                      : null,
                ),
                title: Text(_periodName(context, period)),
                trailing: settings.period == period
                    ? Icon(AppIcons.check, color: context.chroma.success)
                    : null,
                onTap: () async {
                  final notifier = ref.read(
                    chatRetentionSettingsProvider.notifier,
                  );
                  final saved = await runGuardedAction<bool>(
                    context,
                    event: LogEvents.storageChatRetentionFailed,
                    within: InteractionBudgets.storage,
                    failureMessage: (l10n) =>
                        l10n.failedToSave(l10n.unknownError),
                    action: () async {
                      await notifier.setPeriod(period);
                      return true;
                    },
                  );
                  if (saved == true && context.mounted) Navigator.pop(context);
                },
              ),
            ),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }

  Future<void> _showCleanUp(
    BuildContext context,
    WidgetRef ref,
    ChatRetentionSettings settings,
  ) async {
    final l10n = AppLocalizations.of(context)!;

    final service = ref.read(chatRetentionServiceProvider);
    final count = await runGuardedAction<int>(
      context,
      event: LogEvents.storageChatRetentionCountFailed,
      within: InteractionBudgets.storage,
      failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
      action: service.countPendingCleanup,
    );
    if (count == null || !context.mounted) return;

    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(
          AppIcons.cleaningServicesOutlined,
          color: context.chroma.accent,
          size: 48,
        ),
        title: Text(l10n.cleanUpConfirm),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.cleanUpWarning(_periodName(context, settings.period))),
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: context.chroma.surface,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(
                    AppIcons.infoOutline,
                    size: 20,
                    color: context.chroma.textTertiary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      l10n.emptyChatsToDelete(count),
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: context.chroma.textTertiary,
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
            onPressed: count > 0 ? () => Navigator.pop(context, true) : null,
            child: Text(l10n.cleanUpNow),
          ),
        ],
      ),
    );

    if (!context.mounted) return;
    if (confirmed == true) {
      final deletedCount = await runGuardedAction<int>(
        context,
        event: LogEvents.storageChatRetentionFailed,
        within: InteractionBudgets.storage,
        failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
        action: service.executeCleanup,
      );
      if (deletedCount == null || !context.mounted) return;
      AppFeedback.success(context, l10n.emptyChatsDeleted(deletedCount));
    }
  }
}

class _BudgetSettingsTile extends ConsumerWidget {
  const _BudgetSettingsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final budget = ref.watch(budgetProvider);
    final isBudgetResolved = ref.watch(isBudgetResolvedProvider);
    final notifier = ref.read(budgetProvider.notifier);

    String subtitle;
    if (budget.hasLimits) {
      final parts = <String>[];
      if (budget.dailyLimit != null) {
        parts.add('\$${budget.dailyLimit!.toStringAsFixed(2)}/day');
      }
      if (budget.weeklyLimit != null) {
        parts.add('\$${budget.weeklyLimit!.toStringAsFixed(2)}/week');
      }
      if (budget.monthlyLimit != null) {
        parts.add('\$${budget.monthlyLimit!.toStringAsFixed(2)}/mo');
      }
      subtitle = parts.join(' • ');
    } else {
      subtitle = l10n.noBudgetConfigured;
    }

    return SettingsRow(
      icon: AppIcons.walletOutlined,
      title: l10n.budgetSettings,
      subtitle: subtitle,
      onTap: isBudgetResolved
          ? () {
              if (PlatformUI.isDesktop) {
                Navigator.push(
                  context,
                  platformPageRoute(
                    builder: (_) => BudgetSettingsScreen(
                      budget: budget,
                      notifier: notifier,
                    ),
                  ),
                );
                return;
              }
              showAppSheet(
                context: context,
                isScrollControlled: true,
                builder: (_) =>
                    BudgetSettingsSheet(budget: budget, notifier: notifier),
              );
            }
          : null,
    );
  }
}

class _DebugLogTile extends StatelessWidget {
  const _DebugLogTile();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.bugReportOutlined,
      title: l10n.logSettings,
      subtitle: l10n.logSettingsSubtitle,
      onTap: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const LogSettingsScreen()),
      ),
    );
  }
}
