// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/paywall_copy.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/api/openrouter_service.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/circular_icon_button.dart';
import '../../../../shared/widgets/open_rail/open_corner.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../../shared/widgets/open_rail/kit/pill_segmented.dart';
import '../../data/stats_repository.dart';
import '../../data/providers/budget_provider.dart';
import '../providers/stats_provider.dart';
import '../widgets/budget_settings_sheet.dart';
import '../widgets/settings_scaffold.dart';
import '../widgets/stats_charts.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

class StatsScreen extends ConsumerWidget {
  const StatsScreen({this.chartToday, super.key});

  @visibleForTesting
  final DateTime? chartToday;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final statsAsync = ref.watch(usageStatsProvider);
    final balanceAsync = ref.watch(openRouterBalanceProvider);
    final l10n = AppLocalizations.of(context)!;

    return SettingsScaffold(
      title: l10n.usageStatistics,
      actions: [
        CircularIconButton(
          icon: AppIcons.refresh,
          tooltip: l10n.refresh,
          onPressed: () {
            ref.invalidate(usageStatsProvider);
            ref.invalidate(openRouterBalanceProvider);
          },
        ),
        const SizedBox(width: 4),
      ],
      child: statsAsync.view(
        data: (stats) => _buildStats(context, ref, stats, balanceAsync, l10n),
        loading: () => Center(
          child: CircularProgressIndicator(color: context.chroma.accent),
        ),
        event: LogEvents.settingsUsageStatsLoadFailed,
        style: AsyncErrorStyle.panel,
        onRetry: () => ref.invalidate(usageStatsProvider),
      ),
    );
  }

  Widget _buildStats(
    BuildContext context,
    WidgetRef ref,
    UsageStats stats,
    AsyncValue<OpenRouterBalance?> balanceAsync,
    AppLocalizations l10n,
  ) {
    return ListView(
      padding: EdgeInsets.fromLTRB(
        AppSpacing.l,
        AppSpacing.s,
        AppSpacing.l,
        24 + MediaQuery.of(context).padding.bottom,
      ),
      children: [
        const SectionHeader(label: 'OpenRouter'),
        _BalanceCard(
          balanceAsync: balanceAsync,
          l10n: l10n,
          onBudget: ref.watch(isBudgetResolvedProvider)
              ? () {
                  final budget = ref.read(budgetProvider);
                  final notifier = ref.read(budgetProvider.notifier);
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
                  } else {
                    showAppSheet(
                      context: context,
                      isScrollControlled: true,
                      builder: (_) => BudgetSettingsSheet(
                        budget: budget,
                        notifier: notifier,
                      ),
                    );
                  }
                }
              : null,
        ),
        const SizedBox(height: AppSpacing.l),
        SectionHeader(label: l10n.overview),
        Row(
          children: [
            Expanded(
              child: _StatCard(
                icon: AppIcons.chatBubbleOutline,
                label: l10n.conversations,
                value: stats.totalConversations,
                tone: context.chroma.accent,
              ),
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: _StatCard(
                icon: AppIcons.messageOutlined,
                label: l10n.messages,
                value: stats.totalMessages,
                tone: context.chroma.accent,
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.m),
        Row(
          children: [
            Expanded(
              child: _StatCard(
                icon: AppIcons.starOutline,
                label: l10n.bookmarked,
                value: stats.bookmarkedCount,
                tone: context.chroma.accent,
              ),
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: _StatCard(
                icon: AppIcons.tokenOutlined,
                label: l10n.totalTokens,
                value: stats.totalTokens,
                tokens: true,
                tone: context.chroma.accent,
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.l),
        SectionHeader(label: l10n.messages),
        _CardContainer(
          child: Column(
            children: [
              _StatRow(
                icon: AppIcons.personOutline,
                label: l10n.yourMessages,
                value: StatsNumberFormat.count(context, stats.userMessages),
              ),
              Container(height: 1, color: context.chroma.borderSubtle),
              _StatRow(
                icon: AppIcons.bot,
                label: l10n.aiResponses,
                value: StatsNumberFormat.count(
                  context,
                  stats.assistantMessages,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.l),
        SectionHeader(label: l10n.activity7Days),
        PixelActivityChart(data: stats.conversationsByDate, today: chartToday),
        if (stats.tokensByProvider.isNotEmpty) ...[
          const SizedBox(height: AppSpacing.l),
          SectionHeader(label: l10n.tokensByProvider),
          ProviderUsageBar(
            tokens: {
              for (final entry in stats.tokensByProvider.entries)
                entry.key: entry.value.totalTokens,
            },
          ),
          const SizedBox(height: AppSpacing.s),
          _CardContainer(
            child: Column(
              children: [
                for (final entry in stats.tokensByProvider.entries) ...[
                  _ProviderTokenRow(
                    provider: entry.key,
                    stats: entry.value,
                    l10n: l10n,
                  ),
                  if (entry.key != stats.tokensByProvider.entries.last.key)
                    Container(height: 1, color: context.chroma.borderSubtle),
                ],
              ],
            ),
          ),
        ],
        if (stats.messagesByModel.isNotEmpty) ...[
          const SizedBox(height: AppSpacing.l),
          SectionHeader(label: l10n.modelsUsed),
          _CardContainer(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.m),
              child: Column(
                children: [
                  for (final entry in stats.messagesByModel.entries.take(5))
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: _ModelUsageRow(
                        modelId: entry.key,
                        count: entry.value,
                        total: stats.assistantMessages,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _CardContainer extends StatelessWidget {
  final Widget child;
  const _CardContainer({required this.child});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

class _StatCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final int value;
  final bool tokens;
  final Color tone;

  const _StatCard({
    required this.icon,
    required this.label,
    required this.value,
    this.tokens = false,
    required this.tone,
  });

  @override
  Widget build(BuildContext context) {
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
          Icon(icon, color: tone, size: 18),
          const SizedBox(height: AppSpacing.s),
          CountUpStatNumber(value: value, tokens: tokens),
          const SizedBox(height: AppSpacing.s),
          Text(
            label,
            style: AppTypography.stubBody.copyWith(
              color: context.chroma.textSecondary,
            ),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}

class _StatRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;

  const _StatRow({
    required this.icon,
    required this.label,
    required this.value,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.m,
        vertical: AppSpacing.m,
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: context.chroma.accent),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13.5,
                color: context.chroma.textPrimary,
                height: 1.3,
              ),
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontFamily: 'JetBrainsMono',
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: context.chroma.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

class _BalanceCard extends StatefulWidget {
  final AsyncValue<OpenRouterBalance?> balanceAsync;
  final AppLocalizations l10n;
  final VoidCallback? onBudget;

  const _BalanceCard({
    required this.balanceAsync,
    required this.l10n,
    required this.onBudget,
  });

  @override
  State<_BalanceCard> createState() => _BalanceCardState();
}

class _BalanceCardState extends State<_BalanceCard> {
  int _range = 2;

  @override
  Widget build(BuildContext context) {
    final period = switch (_range) {
      0 => widget.l10n.today,
      1 => widget.l10n.thisWeek,
      _ => widget.l10n.thisMonth,
    };
    return OpenCornerBox(
      padding: const EdgeInsets.all(AppSpacing.l),
      radius: AppRadius.m,
      background: context.chroma.surface,
      child: widget.balanceAsync.when(
        data: (balance) {
          if (balance == null) {
            return Row(
              children: [
                Icon(
                  AppIcons.infoOutline,
                  size: 18,
                  color: context.chroma.textTertiary,
                ),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Text(
                    widget.l10n.configureApiKeyForBalance,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13,
                      color: context.chroma.textSecondary,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: double.infinity,
                child: Wrap(
                  // Keeps Budget Settings at the trailing edge on one line,
                  // and lets it drop below only when the row cannot fit.
                  alignment: WrapAlignment.spaceBetween,
                  spacing: AppSpacing.m,
                  runSpacing: AppSpacing.s,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: context.chroma.accentContainer,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: context.chroma.accentBorder,
                          width: 1,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            AppIcons.router,
                            size: 14,
                            color: context.chroma.accent,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'OpenRouter',
                            style: TextStyle(
                              fontFamily: AppTypography.fontFamily,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: context.chroma.accent,
                            ),
                          ),
                        ],
                      ),
                    ),
                    PillChip(
                      label: widget.l10n.budgetSettings,
                      onTap: widget.onBudget,
                    ),
                    // `isFreeTier` means the user's own OpenRouter key is
                    // empty, but the words read as a plan tier next to a credit
                    // balance. Builds that sell no tier hide it; flip
                    // AppConfig.kSubscriptionsEnabled and it returns.
                    if (balance.isFreeTier &&
                        PaywallCopy.showPaidFeatureReminders)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: context.chroma.warningContainer,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          widget.l10n.freeTier.toUpperCase(),
                          style: TextStyle(
                            fontFamily: 'JetBrainsMono',
                            fontSize: 10,
                            fontWeight: FontWeight.w500,
                            color: context.chroma.warning,
                            letterSpacing: 0.4,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: AppSpacing.l),
              if (balance.availableBalance != null) ...[
                // /key reports a spending allowance, not account credits.
                Wrap(
                  spacing: AppSpacing.s,
                  runSpacing: AppSpacing.s,
                  crossAxisAlignment: WrapCrossAlignment.end,
                  children: [
                    Text(
                      StatsNumberFormat.money(
                        context,
                        balance.availableBalance!,
                        balance: true,
                      ),
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 30,
                        fontWeight: FontWeight.w600,
                        color: context.chroma.accent,
                        letterSpacing: -0.6,
                        height: 1.0,
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        widget.l10n.available,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 12.5,
                          color: context.chroma.textTertiary,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: AppSpacing.m),
              Container(height: 1, color: context.chroma.borderSubtle),
              const SizedBox(height: AppSpacing.s),
              Text(
                '${widget.l10n.totalCost} · $period',
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.s),
              PillSegmented<int>(
                value: _range,
                segments: [
                  PillSegment(value: 0, label: widget.l10n.today),
                  PillSegment(value: 1, label: widget.l10n.thisWeek),
                  PillSegment(value: 2, label: widget.l10n.thisMonth),
                ],
                onChanged: (range) => setState(() => _range = range),
              ),
              const SizedBox(height: AppSpacing.m),
              TweenAnimationBuilder<double>(
                key: ValueKey(_range),
                tween: Tween(
                  begin: 0,
                  end: switch (_range) {
                    0 => balance.usageDaily,
                    1 => balance.usageWeekly,
                    _ => balance.usageMonthly,
                  },
                ),
                duration: AppMotion.accessible(context, AppMotionFx.countUp),
                curve: AppMotion.easeCountUp,
                builder: (context, value, _) => Text(
                  StatsNumberFormat.money(context, value),
                  style: AppTypography.statNumber.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
              ),
            ],
          );
        },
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
            const SizedBox(width: AppSpacing.s),
            Text(
              widget.l10n.loadingBalance,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                color: context.chroma.textSecondary,
              ),
            ),
          ],
        ),
        error: (error, _) {
          AppLogger.instance.event(
            LogEvents.uiSectionUnavailable,
            fields: {
              'entityKind': LogValue.token('stats_screen'),
              'errorRuntimeType': LogValue.errorType(error),
              ...failureReasonFields(
                error,
                fallbackCode: AppErrorCode.asyncReadFailed,
              ),
            },
            error: error,
          );
          return Row(
            children: [
              Icon(
                AppIcons.errorOutline,
                size: 18,
                color: context.chroma.danger,
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  widget.l10n.failedToLoadBalance,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    color: context.chroma.danger,
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _ProviderTokenRow extends StatelessWidget {
  final String provider;
  final ProviderTokenStats stats;
  final AppLocalizations l10n;

  const _ProviderTokenRow({
    required this.provider,
    required this.stats,
    required this.l10n,
  });

  @override
  Widget build(BuildContext context) {
    final hasActualTokens =
        stats.promptTokens > 0 || stats.completionTokens > 0;

    return Padding(
      padding: const EdgeInsets.all(AppSpacing.m),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                AppIcons.cloudOutlined,
                size: 16,
                color: context.chroma.accent,
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  providerDisplayName(provider),
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: context.chroma.textPrimary,
                    height: 1.3,
                  ),
                ),
              ),
              Text(
                l10n.syncProgressMessages(stats.messageCount),
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12,
                  color: context.chroma.textTertiary,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.s),
          if (hasActualTokens)
            Row(
              children: [
                Expanded(
                  child: _TokenStat(
                    label: l10n.prompt,
                    value: StatsNumberFormat.tokens(
                      context,
                      stats.promptTokens,
                    ),
                    icon: AppIcons.arrowUpward,
                    tone: context.chroma.warning,
                  ),
                ),
                Expanded(
                  child: _TokenStat(
                    label: l10n.completion,
                    value: StatsNumberFormat.tokens(
                      context,
                      stats.completionTokens,
                    ),
                    icon: AppIcons.arrowDownward,
                    tone: context.chroma.success,
                  ),
                ),
                Expanded(
                  child: _TokenStat(
                    label: l10n.total,
                    value: StatsNumberFormat.tokens(context, stats.totalTokens),
                    icon: AppIcons.functions,
                    tone: context.chroma.accent,
                  ),
                ),
              ],
            )
          else
            Row(
              children: [
                Icon(
                  AppIcons.tokenOutlined,
                  size: 14,
                  color: context.chroma.textTertiary,
                ),
                const SizedBox(width: 4),
                Text(
                  l10n.tokensEstimated(
                    StatsNumberFormat.tokens(context, stats.totalTokens),
                  ),
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12.5,
                    color: context.chroma.textSecondary,
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _TokenStat extends StatelessWidget {
  final String label;
  final String value;
  final IconData icon;
  final Color tone;

  const _TokenStat({
    required this.label,
    required this.value,
    required this.icon,
    required this.tone,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 11, color: tone),
            const SizedBox(width: 2),
            Flexible(
              child: Text(
                label,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 11,
                  color: context.chroma.textTertiary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          value,
          style: TextStyle(
            fontFamily: 'JetBrainsMono',
            fontSize: 14,
            fontWeight: FontWeight.w600,
            color: tone,
          ),
        ),
      ],
    );
  }
}

class _ModelUsageRow extends StatelessWidget {
  final String modelId;
  final int count;
  final int total;

  const _ModelUsageRow({
    required this.modelId,
    required this.count,
    required this.total,
  });

  @override
  Widget build(BuildContext context) {
    final percentage = total > 0 ? (count / total * 100) : 0.0;
    final displayName = modelId.split('/').last;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13,
                  color: context.chroma.textPrimary,
                ),
              ),
            ),
            Text(
              '${StatsNumberFormat.count(context, count)} (${percentage.toStringAsFixed(0)}%)',
              style: TextStyle(
                fontFamily: 'JetBrainsMono',
                fontSize: 11.5,
                color: context.chroma.textTertiary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: LinearProgressIndicator(
            value: percentage / 100,
            backgroundColor: context.chroma.surfaceRaised,
            valueColor: AlwaysStoppedAnimation<Color>(context.chroma.accent),
            minHeight: 6,
          ),
        ),
      ],
    );
  }
}
