// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:intl/intl.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../settings/presentation/providers/system_prompt_provider.dart';
import '../providers/chat_providers.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'conversation_icon.dart';

bool shouldShowConversationSearchCostBreakdown(double ledgerSearchCost) {
  return ledgerSearchCost > 0;
}

String formatConversationCost(double cost) {
  if (cost == 0) {
    return '\$0.00';
  } else if (cost < 0.0001) {
    for (var decimals = 6; decimals <= 20; decimals++) {
      final formatted = cost.toStringAsFixed(decimals);
      if (double.parse(formatted) != 0) {
        return '\$$formatted';
      }
    }
    return '\$${cost.toStringAsExponential(2)}';
  } else if (cost < 0.01) {
    return '\$${cost.toStringAsFixed(6)}';
  } else if (cost < 1) {
    return '\$${cost.toStringAsFixed(4)}';
  } else {
    return '\$${cost.toStringAsFixed(2)}';
  }
}

/// Bottom sheet showing the technical info for a conversation
/// (timestamps, model, system prompt, token + cost stats).
class ConversationTechInfoSheet extends ConsumerWidget {
  final int conversationId;
  final bool showCloseButton;

  const ConversationTechInfoSheet({
    super.key,
    required this.conversationId,
    this.showCloseButton = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final locale = Localizations.localeOf(context).toString();
    final conversationAsync = ref.watch(conversationProvider(conversationId));
    final statsAsync = ref.watch(conversationStatsProvider(conversationId));

    return DraggableScrollableSheet(
      initialChildSize: 0.6,
      minChildSize: 0.3,
      maxChildSize: 0.9,
      expand: false,
      builder: (context, scrollController) => Container(
        decoration: BoxDecoration(
          color: context.chroma.chrome,
          borderRadius: showCloseButton
              ? BorderRadius.circular(AppRadius.l)
              : const BorderRadius.vertical(top: Radius.circular(AppRadius.xl)),
          border: Border(top: BorderSide(color: context.chroma.borderSubtle)),
        ),
        child: Column(
          children: [
            if (!showCloseButton)
              Container(
                margin: const EdgeInsets.only(top: 10),
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: context.chroma.borderStrong,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(
                AppSpacing.l,
                AppSpacing.l,
                AppSpacing.m,
                AppSpacing.s,
              ),
              child: Row(
                children: [
                  Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: context.chroma.accentContainer,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: context.chroma.accentBorder),
                    ),
                    child: Icon(
                      AppIcons.infoOutline,
                      size: 16,
                      color: context.chroma.accent,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.m),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          l10n.technicalInfo,
                          style: AppTypography.sheetTitle.copyWith(
                            color: context.chroma.textPrimary,
                          ),
                        ),
                        if (conversationAsync.value?.title case final title?)
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.supporting.copyWith(
                              color: context.chroma.textTertiary,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (showCloseButton)
                    Interactive(
                      style: InteractiveStyle.iconGhost,
                      onTap: () => Navigator.pop(context),
                      semanticLabel: MaterialLocalizations.of(
                        context,
                      ).closeButtonTooltip,
                      child: SizedBox(
                        width: 32,
                        height: 32,
                        child: Icon(
                          AppIcons.close,
                          size: 16,
                          color: context.chroma.textSecondary,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Divider(height: 1, color: context.chroma.borderSubtle),
            Expanded(
              child: conversationAsync.view(
                data: (conversation) {
                  if (conversation == null) {
                    return Center(
                      child: Text(
                        l10n.errorLoadingConversations,
                        style: TextStyle(color: context.chroma.textTertiary),
                      ),
                    );
                  }
                  return ListView(
                    controller: scrollController,
                    padding: const EdgeInsets.all(AppSpacing.l),
                    children: [
                      _SectionHeader(label: l10n.conversationDetails),
                      _InfoCard(
                        children: [
                          _InfoRow(
                            label: l10n.createdAt,
                            value: _formatDateTime(
                              conversation.createdAt,
                              locale,
                            ),
                          ),
                          _InfoRow(
                            label: l10n.lastUpdated,
                            value: _formatDateTime(
                              conversation.updatedAt,
                              locale,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: AppSpacing.l),
                      _SectionHeader(label: l10n.model),
                      _InfoCard(
                        children: [
                          _InfoRow(
                            label: l10n.model,
                            value: conversation.modelId != null
                                ? _formatModelName(conversation.modelId!)
                                : l10n.notAvailable,
                          ),
                          _InfoRow(
                            label: l10n.provider,
                            value: conversation.providerId != null
                                ? _formatProviderName(conversation.providerId!)
                                : l10n.unknownProvider,
                          ),
                        ],
                      ),
                      const SizedBox(height: AppSpacing.l),
                      _SectionHeader(label: l10n.systemPrompt),
                      _SystemPromptCard(
                        systemPromptId: conversation.systemPromptId,
                      ),
                      const SizedBox(height: AppSpacing.l),
                      _SectionHeader(label: l10n.usageStatistics),
                      statsAsync.view(
                        data: (stats) => _InfoCard(
                          children: [
                            _InfoRow(
                              label: l10n.messageCount,
                              value:
                                  '${stats.messageCount} (${stats.userMessages} / ${stats.assistantMessages})',
                            ),
                            _InfoRow(
                              label: l10n.totalPromptTokens,
                              value: _formatNumber(stats.totalPromptTokens),
                            ),
                            _InfoRow(
                              label: l10n.totalCompletionTokens,
                              value: _formatNumber(stats.totalCompletionTokens),
                            ),
                            _InfoRow(
                              label: l10n.totalCost,
                              value: formatConversationCost(stats.totalCost),
                              valueColor: context.chroma.accent,
                            ),
                            if (shouldShowConversationSearchCostBreakdown(
                              stats.searchCost,
                            )) ...[
                              Divider(
                                height: 1,
                                color: context.chroma.borderSubtle,
                              ),
                              _InfoRow(
                                label: l10n.webSearchUsedInConversation,
                                value: l10n.yes,
                                valueColor: context.chroma.success,
                              ),
                              _InfoRow(
                                label: l10n.webSearchCost,
                                value: formatConversationCost(stats.searchCost),
                              ),
                            ],
                          ],
                        ),
                        loading: () => Center(
                          child: Padding(
                            padding: const EdgeInsets.all(AppSpacing.l),
                            child: CircularProgressIndicator(
                              color: context.chroma.accent,
                            ),
                          ),
                        ),
                        event: LogEvents.chatConversationStatsLoadFailed,
                        style: AsyncErrorStyle.inline,
                        onRetry: () => ref.invalidate(
                          conversationStatsProvider(conversationId),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xxl),
                    ],
                  );
                },
                loading: () => Center(
                  child: CircularProgressIndicator(
                    color: context.chroma.accent,
                  ),
                ),
                event: LogEvents.chatConversationRecordLoadFailed,
                style: AsyncErrorStyle.panel,
                onRetry: () =>
                    ref.invalidate(conversationProvider(conversationId)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatDateTime(DateTime dt, String locale) {
    final dateFormat = DateFormat.yMMMd(locale);
    final timeFormat = DateFormat.jm(locale);
    return '${dateFormat.format(dt)} ${timeFormat.format(dt)}';
  }

  String _formatModelName(String modelId) {
    String name = modelId;
    if (modelId.contains('/')) {
      name = modelId.split('/').last;
    }
    if (name.contains(':')) {
      name = name.split(':').first;
    }
    return name
        .replaceAll('-exp', '')
        .replaceAll('-preview', ' Preview')
        .replaceAll('-latest', '');
  }

  String _formatProviderName(String providerId) {
    switch (providerId.toLowerCase()) {
      case 'openrouter':
        return 'OpenRouter';
      case 'openai':
        return 'OpenAI';
      case 'google':
        return 'Google';
      case 'anthropic':
        return 'Anthropic';
      default:
        return providerId[0].toUpperCase() + providerId.substring(1);
    }
  }

  String _formatNumber(int number) {
    if (number >= 1000000) {
      return '${(number / 1000000).toStringAsFixed(1)}M';
    } else if (number >= 1000) {
      return '${(number / 1000).toStringAsFixed(1)}K';
    }
    return number.toString();
  }
}

class _SectionHeader extends StatelessWidget {
  final String label;
  const _SectionHeader({required this.label});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s),
      child: Text(
        label.toUpperCase(),
        style: AppTypography.mono.copyWith(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: context.chroma.textTertiary,
          letterSpacing: 0.88,
        ),
      ),
    );
  }
}

class _InfoCard extends StatelessWidget {
  final List<Widget> children;

  const _InfoCard({required this.children});

  @override
  Widget build(BuildContext context) {
    final rowsOnly = children.every((child) => child is _InfoRow);
    return Container(
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle),
      ),
      padding: rowsOnly ? EdgeInsets.zero : const EdgeInsets.all(AppSpacing.m),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var index = 0; index < children.length; index++) ...[
            if (rowsOnly && index > 0)
              Divider(height: 1, color: context.chroma.borderSubtle),
            children[index],
          ],
        ],
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  final String label;
  final String value;
  final Color? valueColor;

  const _InfoRow({required this.label, required this.value, this.valueColor});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 12),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: AppTypography.supporting.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
          const SizedBox(width: AppSpacing.l),
          Flexible(
            child: Text(
              value,
              style: AppTypography.mono.copyWith(
                color: valueColor ?? context.chroma.textPrimary,
              ),
              textAlign: TextAlign.end,
            ),
          ),
        ],
      ),
    );
  }
}

class _SystemPromptCard extends ConsumerWidget {
  final int? systemPromptId;

  const _SystemPromptCard({required this.systemPromptId});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;

    if (systemPromptId == null) {
      return _InfoCard(
        children: [
          Row(
            children: [
              Icon(
                AppIcons.doNotDisturb,
                size: 16,
                color: context.chroma.textDisabled,
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  l10n.noSystemPromptDescription,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    color: context.chroma.textTertiary,
                    fontStyle: FontStyle.italic,
                  ),
                ),
              ),
            ],
          ),
        ],
      );
    }

    final promptAsync = ref.watch(systemPromptByIdProvider(systemPromptId!));

    return promptAsync.when(
      data: (prompt) {
        if (prompt == null) {
          return _InfoCard(
            children: [
              Text(
                l10n.notAvailable,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13,
                  color: context.chroma.textTertiary,
                ),
              ),
            ],
          );
        }
        return _InfoCard(
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                systemPromptIconWidget(
                  prompt.icon,
                  builtInKey: prompt.builtInKey,
                  size: 18,
                  color: context.chroma.textSecondary,
                ),
                const SizedBox(width: AppSpacing.s + 2),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        prompt.name,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: context.chroma.textPrimary,
                        ),
                      ),
                      if (prompt.content.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          prompt.content,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: AppTypography.fontFamily,
                            fontSize: 12,
                            color: context.chroma.textTertiary,
                            height: 1.5,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ],
        );
      },
      loading: () => _InfoCard(
        children: [
          Center(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.s),
              child: CircularProgressIndicator(color: context.chroma.accent),
            ),
          ),
        ],
      ),
      error: (e, _) {
        AppLogger.instance.event(
          LogEvents.uiSectionUnavailable,
          fields: {
            'entityKind': LogValue.token('conversation_tech_info_sheet'),
            'errorRuntimeType': LogValue.errorType(e),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: e,
        );
        return _InfoCard(
          children: [
            Text(
              l10n.notAvailable,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                color: context.chroma.danger,
              ),
            ),
          ],
        );
      },
    );
  }
}
