// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../../settings/presentation/providers/system_prompt_provider.dart';
import '../providers/chat_providers.dart';
import '../../../../core/config/app_icons.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'conversation_icon.dart';
import '../../../../core/navigation/app_routes.dart';

/// Provider for the current conversation's system prompt
final conversationSystemPromptProvider =
    FutureProvider.family<SystemPrompt?, int>((ref, conversationId) async {
      final conversationRepo = ref.watch(conversationRepositoryProvider);

      final conversation = await conversationRepo.getConversation(
        conversationId,
      );
      final promptId = conversation?.systemPromptId;
      if (promptId != null) {
        return ref.watch(systemPromptByIdProvider(promptId).future);
      }

      // Return null if no prompt is set (no default)
      return null;
    });

/// Provider for storing selected prompt for NEW chats (before conversation is created)
final pendingSystemPromptProvider =
    NotifierProvider<PendingSystemPromptNotifier, SystemPrompt?>(
      PendingSystemPromptNotifier.new,
    );

/// System prompt waiting to be applied to a new conversation.
class PendingSystemPromptNotifier extends Notifier<SystemPrompt?> {
  @override
  SystemPrompt? build() => null;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  SystemPrompt? get state => super.state;

  @override
  set state(SystemPrompt? value) => super.state = value;

  @override
  bool updateShouldNotify(SystemPrompt? previous, SystemPrompt? next) =>
      !identical(previous, next);
}

/// Compact system prompt selector for the chat app bar
class SystemPromptSelector extends ConsumerWidget {
  final int? conversationId;
  final VoidCallback? onChanged;

  const SystemPromptSelector({super.key, this.conversationId, this.onChanged});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // For new chats, use the pending prompt provider
    if (conversationId == null) {
      final pendingPrompt = ref.watch(pendingSystemPromptProvider);
      return _buildSelector(context, ref, pendingPrompt);
    }

    // For existing chats, use the conversation's prompt
    final promptAsync = ref.watch(
      conversationSystemPromptProvider(conversationId!),
    );

    return promptAsync.view(
      data: (prompt) => _buildSelector(context, ref, prompt),
      loading: () => const SizedBox(
        width: 40,
        height: 40,
        child: Center(
          child: SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      ),
      event: LogEvents.uiSectionUnavailable,
      fields: {'section': LogValue.token('chat_system_prompt_selector')},
      degradedInstead: () => _buildSelector(context, ref, null),
      degradedBecause:
          'selector_stays_tappable_sheet_reports_prompt_load_failure',
    );
  }

  Widget _buildSelector(
    BuildContext context,
    WidgetRef ref,
    SystemPrompt? prompt,
  ) {
    final hasPrompt = prompt != null;
    final l10n = AppLocalizations.of(context)!;

    final compact = PlatformUI.isMobile;

    return Tooltip(
      message: prompt?.name ?? l10n.noSystemPromptTooltip,
      child: Interactive(
        style: InteractiveStyle.pill,
        onTap: () => _showPromptSelector(context, ref),
        borderRadius: AppRadius.rPill,
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 10 : 14,
            vertical: 8,
          ),
          decoration: BoxDecoration(
            color: hasPrompt
                ? context.chroma.accentContainer
                : context.chroma.surface,
            border: Border.all(
              color: hasPrompt
                  ? context.chroma.accentBorder
                  : context.chroma.borderSubtle,
            ),
            borderRadius: AppRadius.rPill,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (hasPrompt)
                systemPromptIconWidget(
                  prompt.icon,
                  builtInKey: prompt.builtInKey,
                  size: 16,
                  color: context.chroma.accentInk,
                )
              else
                Icon(
                  AppIcons.psychologyOutlined,
                  size: 16,
                  color: context.chroma.textTertiary,
                ),
              if (!compact) ...[
                const SizedBox(width: 8),
                Text(
                  hasPrompt ? prompt.name : l10n.systemPromptLabel,
                  style: AppTypography.compactLabel.copyWith(
                    color: hasPrompt
                        ? context.chroma.textPrimary
                        : context.chroma.textTertiary,
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  AppIcons.expandMore,
                  size: 16,
                  color: context.chroma.textTertiary,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  void _showPromptSelector(BuildContext context, WidgetRef ref) {
    showSystemPromptSheet(
      context: context,
      conversationId: conversationId,
      onChanged: onChanged,
    );
  }
}

/// Public entry point for the system-prompt picker sheet. Used by the
/// chat top bar's [more] menu after the redesign moved the inline
/// SystemPromptSelector button out of the AppBar.
Future<void> showSystemPromptSheet({
  required BuildContext context,
  required int? conversationId,
  VoidCallback? onChanged,
}) {
  return showAppSheet(
    context: context,
    showGrabHandle: false,
    isScrollControlled: true,
    builder: (context) => DraggableScrollableSheet(
      initialChildSize: 0.5,
      minChildSize: 0.3,
      maxChildSize: 0.8,
      expand: false,
      builder: (context, scrollController) => _SystemPromptPickerSheet(
        scrollController: scrollController,
        conversationId: conversationId,
        onChanged: onChanged,
      ),
    ),
  );
}

class _SystemPromptPickerSheet extends ConsumerWidget {
  final ScrollController scrollController;
  final int? conversationId;
  final VoidCallback? onChanged;

  const _SystemPromptPickerSheet({
    required this.scrollController,
    this.conversationId,
    this.onChanged,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final promptsAsync = ref.watch(systemPromptsProvider);
    final l10n = AppLocalizations.of(context)!;

    int? currentPromptId;
    if (conversationId != null) {
      final currentPromptAsync = ref.watch(
        conversationSystemPromptProvider(conversationId!),
      );
      currentPromptId = currentPromptAsync.value?.id;
    } else {
      final pendingPrompt = ref.watch(pendingSystemPromptProvider);
      currentPromptId = pendingPrompt?.id;
    }

    return Column(
      children: [
        Container(
          margin: const EdgeInsets.only(top: AppSpacing.m),
          width: 36,
          height: 4,
          decoration: BoxDecoration(
            color: context.chroma.borderStrong,
            borderRadius: AppRadius.rPill,
          ),
        ),
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            AppSpacing.l,
            AppSpacing.l,
            AppSpacing.s,
            AppSpacing.m,
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  l10n.systemPromptLabel,
                  style: AppTypography.sheetTitle.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
              ),
              Interactive(
                style: InteractiveStyle.icon,
                onTap: () => Navigator.pop(context),
                semanticLabel: l10n.close,
                child: const Icon(AppIcons.close, size: 18),
              ),
            ],
          ),
        ),
        _PromptRow(
          icon: AppIcons.doNotDisturbOutlined,
          title: l10n.none,
          subtitle: l10n.noSystemPromptTooltip,
          isSelected: currentPromptId == null,
          isLocked: false,
          onTap: () => _clearPrompt(context, ref),
        ),
        Expanded(
          child: promptsAsync.view(
            data: (prompts) => prompts.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpacing.xl),
                      child: Text(
                        l10n.noCustomPromptsYet,
                        textAlign: TextAlign.center,
                        style: AppTypography.note.copyWith(
                          color: context.chroma.textTertiary,
                        ),
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: scrollController,
                    padding: EdgeInsets.zero,
                    itemCount: prompts.length,
                    itemBuilder: (context, index) {
                      final prompt = prompts[index];
                      final isSelected = prompt.id == currentPromptId;
                      final firstLine = prompt.content.split('\n').first;

                      return _PromptRow(
                        iconName: prompt.icon,
                        builtInKey: prompt.builtInKey,
                        title: prompt.name,
                        subtitle: firstLine,
                        isSelected: isSelected,
                        isLocked: false,
                        onTap: () => _selectPrompt(context, ref, prompt),
                      );
                    },
                  ),
            loading: () => const Center(child: CircularProgressIndicator()),
            event: LogEvents.settingsSystemPromptListLoadFailed,
            style: AsyncErrorStyle.inline,
            onRetry: () => ref.invalidate(systemPromptsProvider),
          ),
        ),
        _ManagePromptsRow(
          label: l10n.managePrompts,
          onTap: () {
            final navigator = Navigator.of(context);
            Navigator.pop(context);
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!navigator.mounted) return;
              navigator.context.pushRoute(
                const AssistantHubRoute(tab: 'personas'),
              );
            });
          },
        ),
      ],
    );
  }

  Future<void> _selectPrompt(
    BuildContext context,
    WidgetRef ref,
    SystemPrompt prompt,
  ) => _applyPrompt(context, ref, prompt);

  Future<void> _clearPrompt(BuildContext context, WidgetRef ref) =>
      _applyPrompt(context, ref, null);

  Future<void> _applyPrompt(
    BuildContext context,
    WidgetRef ref,
    SystemPrompt? prompt,
  ) async {
    final stopwatch = Stopwatch()..start();
    final fields = {
      'operation': LogValue.token('select_persona'),
      if (conversationId != null)
        'conversationId': LogValue.count(conversationId!),
      'cleared': LogValue.flag(prompt == null),
    };
    AppLogger.instance.event(
      LogEvents.uiSystemPromptEditObserved,
      fields: {...fields, 'phase': LogValue.token('started')},
    );

    if (conversationId == null) {
      ref.read(pendingSystemPromptProvider.notifier).state = prompt;
    } else {
      final conversationRepo = ref.read(conversationRepositoryProvider);
      final saved = await runGuardedAction<bool>(
        context,
        event: LogEvents.settingsSystemPromptWriteFailed,
        fields: fields,
        failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
        action: () async {
          await conversationRepo.updateSystemPrompt(
            conversationId!,
            prompt?.id,
          );
          return true;
        },
      );
      if (!context.mounted || saved != true) return;
      ref.invalidate(conversationSystemPromptProvider(conversationId!));
      ref.invalidate(conversationProvider(conversationId!));
    }

    // Publish the persona's model only after persistence succeeds. A rejected
    // write must leave the composer's previous selection intact.
    if (prompt?.defaultModelKey != null) {
      ref.read(selectedModelKeyProvider.notifier).state =
          prompt!.defaultModelKey;
    }
    AppLogger.instance.event(
      LogEvents.uiSystemPromptEditOk,
      fields: {...fields, 'elapsedMs': LogValue.elapsed(stopwatch.elapsed)},
    );
    onChanged?.call();
    if (context.mounted) Navigator.pop(context);
  }
}

/// A single prompt entry (None / built-in / custom). Uses
/// `Interactive(InteractiveStyle.row)` for hover + selected
/// states, with the accent left rail driven by [isSelected].
class _PromptRow extends StatelessWidget {
  final IconData? icon;
  final String? iconName;
  final String? builtInKey;
  final String title;
  final String subtitle;
  final bool isSelected;
  final bool isLocked;
  final VoidCallback onTap;

  const _PromptRow({
    this.icon,
    this.iconName,
    this.builtInKey,
    required this.title,
    required this.subtitle,
    required this.isSelected,
    required this.isLocked,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final tileBg = isSelected
        ? context.chroma.accentContainer
        : context.chroma.surfaceRaised;
    final tileFg = isSelected
        ? context.chroma.accentInk
        : context.chroma.textSecondary;

    final row = Row(
      children: [
        Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: tileBg,
            borderRadius: AppRadius.rS,
            border: isSelected
                ? Border.all(color: context.chroma.accentBorder, width: 1)
                : null,
          ),
          alignment: Alignment.center,
          child: iconName != null || builtInKey != null
              ? systemPromptIconWidget(
                  iconName,
                  builtInKey: builtInKey,
                  size: 20,
                  color: tileFg,
                )
              : Icon(icon, size: 18, color: tileFg),
        ),
        const SizedBox(width: AppSpacing.m),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.rowTitle.copyWith(
                  color: context.chroma.textPrimary,
                  fontWeight: isSelected ? FontWeight.w700 : FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.note.copyWith(
                  color: context.chroma.textTertiary,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: AppSpacing.s),
        if (isLocked)
          Icon(AppIcons.lock, size: 16, color: context.chroma.textDisabled)
        else if (isSelected)
          Icon(AppIcons.checkCircle, size: 18, color: context.chroma.accent),
      ],
    );

    final wrapped = isLocked ? Opacity(opacity: 0.5, child: row) : row;

    return Interactive(
      style: InteractiveStyle.row,
      active: isSelected,
      onTap: onTap,
      child: wrapped,
    );
  }
}

/// Footer row that navigates to the System Prompts management
/// screen. Same hover treatment as `_PromptRow` so the sheet
/// reads as a single list rather than a list + button.
class _ManagePromptsRow extends StatelessWidget {
  final String label;
  final VoidCallback onTap;

  const _ManagePromptsRow({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.row,
      onTap: onTap,
      semanticLabel: label,
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: context.chroma.surfaceRaised,
              borderRadius: AppRadius.rS,
            ),
            alignment: Alignment.center,
            child: Icon(
              AppIcons.settingsOutlined,
              size: 18,
              color: context.chroma.textSecondary,
            ),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Text(
              label,
              style: AppTypography.rowTitle.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          Transform.flip(
            flipX: Directionality.of(context) == TextDirection.rtl,
            child: Icon(
              AppIcons.chevronRight,
              size: 18,
              color: context.chroma.textTertiary,
            ),
          ),
        ],
      ),
    );
  }
}
