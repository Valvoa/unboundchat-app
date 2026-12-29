// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../chat/presentation/widgets/conversation_icon.dart';
import '../providers/system_prompt_provider.dart';
import '../widgets/system_prompt_editor_dialog.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

class SystemPromptsBody extends ConsumerWidget {
  const SystemPromptsBody({
    super.key,
    this.embedded = false,
    this.standaloneBottomInset,
  });

  final bool embedded;
  final double? standaloneBottomInset;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final promptsAsync = ref.watch(systemPromptsProvider);
    final l10n = AppLocalizations.of(context)!;

    final content = promptsAsync.view(
      data: (prompts) => _buildList(context, ref, prompts, l10n),
      loading: () => Center(
        child: CircularProgressIndicator(color: context.chroma.accent),
      ),
      event: LogEvents.settingsSystemPromptListLoadFailed,
      style: AsyncErrorStyle.panel,
      onRetry: () => ref.invalidate(systemPromptsProvider),
    );

    if (!embedded) return content;
    return SafeArea(
      child: Column(
        children: [
          Row(
            children: [
              Expanded(child: SectionHeader(label: l10n.systemPrompts)),
              Tooltip(
                message: l10n.createPrompt,
                child: PillChip(
                  label: l10n.custom,
                  icon: AppIcons.add,
                  onTap: () => showCreate(context, ref),
                ),
              ),
              const SizedBox(width: AppSpacing.s),
            ],
          ),
          Expanded(child: content),
        ],
      ),
    );
  }

  Widget _buildList(
    BuildContext context,
    WidgetRef ref,
    List<SystemPrompt> prompts,
    AppLocalizations l10n,
  ) {
    final listPadding = EdgeInsets.fromLTRB(
      AppSpacing.l,
      AppSpacing.s,
      AppSpacing.l,
      24 +
          (embedded
              ? 0
              : standaloneBottomInset ?? MediaQuery.paddingOf(context).bottom),
    );

    if (prompts.isEmpty) {
      return ListView(
        padding: listPadding,
        children: [_EmptyState(onCreate: () => showCreate(context, ref))],
      );
    }

    final hasDefaultPrompt = prompts.any((p) => p.isDefault);
    final screenContext = context;

    Widget cardFor(SystemPrompt prompt) => _PromptCard(
      prompt: prompt,
      grid: embedded,
      onTap: (tapContext) async {
        final saved = await ref
            .read(systemPromptNotifierProvider.notifier)
            .setDefaultPrompt(prompt.id);
        if (!saved && tapContext.mounted) {
          _showWriteFailure(tapContext);
          return;
        }
        if (saved && tapContext.mounted) {
          AppFeedback.success(tapContext, l10n.promptSetAsDefault(prompt.name));
        }
      },
      onEdit: () => _showEditDialog(screenContext, ref, prompt),
      onDelete: () => _showDeleteConfirmation(screenContext, ref, prompt),
      onReset: () => _showResetConfirmation(screenContext, ref, prompt),
      canEdit: true,
      canDelete: true,
    );

    return ListView(
      padding: listPadding,
      children: [
        _NoneCard(
          isDefault: !hasDefaultPrompt,
          onTap: (tapContext) async {
            final saved = await ref
                .read(systemPromptNotifierProvider.notifier)
                .clearDefault();
            if (!saved && tapContext.mounted) {
              _showWriteFailure(tapContext);
              return;
            }
            if (saved && tapContext.mounted) {
              AppFeedback.success(tapContext, l10n.defaultCleared);
            }
          },
        ),
        const SizedBox(height: AppSpacing.s),
        if (embedded)
          LayoutBuilder(
            builder: (context, constraints) {
              const gap = AppSpacing.s;
              final columns = ((constraints.maxWidth + gap) / (150 + gap))
                  .floor()
                  .clamp(1, 4);
              final width =
                  (constraints.maxWidth - (columns - 1) * gap) / columns;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final prompt in prompts)
                    SizedBox(width: width, child: cardFor(prompt)),
                ],
              );
            },
          )
        else
          for (final prompt in prompts) ...[
            cardFor(prompt),
            const SizedBox(height: AppSpacing.s),
          ],
      ],
    );
  }

  String _promptLogKind(SystemPrompt prompt) =>
      prompt.isBuiltIn ? 'built_in' : 'custom';

  static void _showWriteFailure(BuildContext context) {
    if (!context.mounted) return;
    final l10n = AppLocalizations.of(context)!;
    AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
  }

  static Future<void> showCreate(BuildContext context, WidgetRef ref) async {
    final result = await showSystemPromptEditor(
      context,
      navigator: Navigator.maybeOf(context),
    );

    if (result != null && context.mounted) {
      final created = await ref
          .read(systemPromptNotifierProvider.notifier)
          .createPrompt(
            name: result['name']!,
            content: result['content']!,
            icon: result['icon'],
            defaultModelKey: (result['defaultModelKey'] ?? '').isEmpty
                ? null
                : result['defaultModelKey'],
          );
      if (created == null && context.mounted) {
        _showWriteFailure(context);
      }
    }
  }

  Future<void> _showEditDialog(
    BuildContext context,
    WidgetRef ref,
    SystemPrompt prompt,
  ) async {
    final promptKind = _promptLogKind(prompt);
    if (!context.mounted) {
      AppLogger.instance.event(
        LogEvents.uiSystemPromptEditDegraded,
        fields: {
          'state': LogValue.token('context_unmounted'),
          'prompt': LogValue.ref(LogRef.rowId(prompt.id)),
          'promptKind': LogValue.token(promptKind),
        },
      );
      return;
    }

    AppLogger.instance.event(
      LogEvents.uiSystemPromptEditObserved,
      fields: {
        'state': LogValue.token('requested'),
        'prompt': LogValue.ref(LogRef.rowId(prompt.id)),
        'promptKind': LogValue.token(promptKind),
      },
    );

    final navigator = Navigator.maybeOf(context);
    final result = await showSystemPromptEditor(
      context,
      prompt: prompt,
      navigator: navigator,
    );
    if (result == null) {
      AppLogger.instance.event(
        LogEvents.uiSystemPromptEditObserved,
        fields: {
          'state': LogValue.token('dismissed'),
          'prompt': LogValue.ref(LogRef.rowId(prompt.id)),
          'promptKind': LogValue.token(promptKind),
        },
      );
      return;
    }

    if (!context.mounted) {
      AppLogger.instance.event(
        LogEvents.uiSystemPromptEditDegraded,
        fields: {
          'state': LogValue.token('result_context_unmounted'),
          'prompt': LogValue.ref(LogRef.rowId(prompt.id)),
          'promptKind': LogValue.token(promptKind),
        },
      );
      return;
    }

    AppLogger.instance.event(
      LogEvents.uiSystemPromptEditObserved,
      fields: {
        'state': LogValue.token('result_received'),
        'prompt': LogValue.ref(LogRef.rowId(prompt.id)),
        'promptKind': LogValue.token(promptKind),
      },
    );

    final updated = await ref
        .read(systemPromptNotifierProvider.notifier)
        .updatePrompt(
          id: prompt.id,
          name: result['name'],
          content: result['content'],
          icon: result['icon'],
          defaultModelKey: (result['defaultModelKey'] ?? '').isEmpty
              ? null
              : result['defaultModelKey'],
          clearDefaultModelKey: (result['defaultModelKey'] ?? '').isEmpty,
        );

    if (updated == null && context.mounted) {
      _showWriteFailure(context);
      AppLogger.instance.event(
        LogEvents.uiSystemPromptEditDegraded,
        fields: {
          'state': LogValue.token('update_unavailable'),
          'prompt': LogValue.ref(LogRef.rowId(prompt.id)),
          'promptKind': LogValue.token(promptKind),
        },
      );
      return;
    }

    AppLogger.instance.event(
      LogEvents.uiSystemPromptEditOk,
      fields: {
        'prompt': LogValue.ref(LogRef.rowId(prompt.id)),
        'promptKind': LogValue.token(promptKind),
      },
    );
  }

  Future<void> _showDeleteConfirmation(
    BuildContext context,
    WidgetRef ref,
    SystemPrompt prompt,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.deletePrompt),
        content: Text(l10n.deletePromptConfirm(prompt.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: context.chroma.danger),
            child: Text(l10n.delete),
          ),
        ],
      ),
    );

    if (confirmed == true && context.mounted) {
      final deleted = await ref
          .read(systemPromptNotifierProvider.notifier)
          .deletePrompt(prompt.id);
      if (!deleted && context.mounted) {
        _showWriteFailure(context);
      }
    }
  }

  Future<void> _showResetConfirmation(
    BuildContext context,
    WidgetRef ref,
    SystemPrompt prompt,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.resetToDefault),
        content: Text(l10n.resetPromptConfirm(prompt.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.resetToDefault),
          ),
        ],
      ),
    );

    if (confirmed == true && context.mounted) {
      final reset = await ref
          .read(systemPromptNotifierProvider.notifier)
          .resetBuiltInPrompt(prompt.id);
      if (!context.mounted) return;
      if (reset == null) {
        _showWriteFailure(context);
      } else {
        AppFeedback.success(context, l10n.promptReset);
      }
    }
  }
}

class _NoneCard extends StatelessWidget {
  final bool isDefault;
  final ValueChanged<BuildContext> onTap;
  const _NoneCard({required this.isDefault, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Interactive(
      style: InteractiveStyle.plan,
      active: isDefault,
      onTap: () => onTap(context),
      semanticLabel: l10n.none,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: isDefault
                  ? context.chroma.accentContainer
                  : context.chroma.surfaceRaised,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isDefault
                    ? context.chroma.accentBorder
                    : context.chroma.borderSubtle,
                width: 1,
              ),
            ),
            alignment: Alignment.center,
            child: Icon(
              AppIcons.doNotDisturbOutlined,
              size: 18,
              color: isDefault
                  ? context.chroma.accentInk
                  : context.chroma.textTertiary,
            ),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Text(
                      l10n.none,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: context.chroma.textPrimary,
                        height: 1.3,
                      ),
                    ),
                    if (isDefault) ...[
                      const SizedBox(width: AppSpacing.s),
                      _DefaultBadge(label: l10n.defaultLabel),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  l10n.noSystemPromptDescription,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12.5,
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
  }
}

class _PromptCard extends StatelessWidget {
  final SystemPrompt prompt;
  final bool grid;
  final ValueChanged<BuildContext> onTap;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback onReset;
  final bool canEdit;
  final bool canDelete;

  const _PromptCard({
    required this.prompt,
    this.grid = false,
    required this.onTap,
    required this.onEdit,
    required this.onDelete,
    required this.onReset,
    required this.canEdit,
    required this.canDelete,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final canReset = prompt.builtInKey != null;
    final canDeletePrompt = prompt.builtInKey == null && canDelete;

    if (grid) {
      return Interactive(
        style: InteractiveStyle.plan,
        active: prompt.isDefault,
        onTap: () => onTap(context),
        semanticLabel: prompt.name,
        child: SizedBox(
          height: 126,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: context.chroma.surface,
                      borderRadius: BorderRadius.circular(AppRadius.tile),
                    ),
                    child: systemPromptIconWidget(
                      prompt.icon,
                      builtInKey: prompt.builtInKey,
                      size: 20,
                      color: context.chroma.accentInk,
                    ),
                  ),
                  const Spacer(),
                  if (canEdit)
                    _PromptActionButton(
                      icon: AppIcons.editOutlined,
                      label: l10n.edit,
                      promptId: prompt.id,
                      promptKind: prompt.isBuiltIn ? 'built_in' : 'custom',
                      onTap: onEdit,
                    ),
                  if (canReset || canDeletePrompt)
                    _RowMenu(
                      onDelete: canDeletePrompt ? onDelete : null,
                      onReset: canReset ? onReset : null,
                      promptId: prompt.id,
                      promptKind: prompt.isBuiltIn ? 'built_in' : 'custom',
                    ),
                ],
              ),
              const SizedBox(height: AppSpacing.s),
              Text(
                prompt.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.rowTitle.copyWith(
                  color: context.chroma.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              Expanded(
                child: Text(
                  prompt.content,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.optionDescription.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Interactive(
      style: InteractiveStyle.plan,
      active: prompt.isDefault,
      onTap: null,
      semanticLabel: prompt.name,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: _PromptTapTarget(
                  semanticLabel: prompt.name,
                  onTap: () => onTap(context),
                  child: Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: prompt.isDefault
                              ? context.chroma.accentContainer
                              : context.chroma.surfaceRaised,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: prompt.isDefault
                                ? context.chroma.accentBorder
                                : context.chroma.borderSubtle,
                            width: 1,
                          ),
                        ),
                        alignment: Alignment.center,
                        child: systemPromptIconWidget(
                          prompt.icon,
                          builtInKey: prompt.builtInKey,
                          size: 18,
                          color: prompt.isDefault
                              ? context.chroma.accentInk
                              : context.chroma.textPrimary,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.m),
                      Expanded(
                        child: Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: AppSpacing.s,
                          runSpacing: AppSpacing.xs,
                          children: [
                            Text(
                              prompt.name,
                              style: TextStyle(
                                fontFamily: AppTypography.fontFamily,
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                                color: context.chroma.textPrimary,
                                height: 1.3,
                              ),
                            ),
                            if (prompt.isDefault)
                              _DefaultBadge(label: l10n.defaultLabel),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.s),
              if (canEdit)
                _PromptActionButton(
                  icon: AppIcons.editOutlined,
                  label: l10n.edit,
                  promptId: prompt.id,
                  promptKind: prompt.isBuiltIn ? 'built_in' : 'custom',
                  onTap: onEdit,
                ),
              if (canReset || canDeletePrompt)
                _RowMenu(
                  onDelete: canDeletePrompt ? onDelete : null,
                  onReset: canReset ? onReset : null,
                  promptId: prompt.id,
                  promptKind: prompt.isBuiltIn ? 'built_in' : 'custom',
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.m),
          _PromptTapTarget(
            onTap: () => onTap(context),
            child: Text(
              prompt.content,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12.5,
                color: context.chroma.textTertiary,
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PromptTapTarget extends StatelessWidget {
  final Widget child;
  final VoidCallback onTap;
  final String? semanticLabel;

  const _PromptTapTarget({
    required this.child,
    required this.onTap,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    final target = MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: child,
      ),
    );

    if (semanticLabel == null) return target;
    return Semantics(label: semanticLabel, button: true, child: target);
  }
}

class _PromptActionButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final int promptId;
  final String promptKind;
  final VoidCallback onTap;

  const _PromptActionButton({
    required this.icon,
    required this.label,
    required this.promptId,
    required this.promptKind,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: label,
      child: Interactive(
        style: InteractiveStyle.icon,
        onTap: () {
          AppLogger.instance.event(
            LogEvents.uiSystemPromptEditObserved,
            fields: {
              'state': LogValue.token('direct_tap'),
              'prompt': LogValue.ref(LogRef.rowId(promptId)),
              'promptKind': LogValue.token(promptKind),
            },
          );
          onTap();
        },
        semanticLabel: label,
        child: Icon(icon, color: context.chroma.textTertiary, size: 18),
      ),
    );
  }
}

class _DefaultBadge extends StatelessWidget {
  final String label;
  const _DefaultBadge({required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: context.chroma.accentContainer,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: context.chroma.accentBorder, width: 1),
      ),
      child: Text(
        label.toUpperCase(),
        style: TextStyle(
          fontFamily: 'JetBrainsMono',
          fontSize: 10,
          fontWeight: FontWeight.w500,
          color: context.chroma.accentInk,
          letterSpacing: 0.4,
        ),
      ),
    );
  }
}

class _RowMenu extends StatelessWidget {
  final VoidCallback? onDelete;
  final VoidCallback? onReset;
  final int promptId;
  final String promptKind;

  const _RowMenu({
    this.onDelete,
    this.onReset,
    required this.promptId,
    required this.promptKind,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return PopupMenuButton<String>(
      icon: Icon(
        AppIcons.moreVert,
        color: context.chroma.textTertiary,
        size: 18,
      ),
      tooltip: '',
      color: context.chroma.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: AppRadius.rM,
        side: BorderSide(color: context.chroma.borderSubtle, width: 1),
      ),
      onSelected: (value) {
        AppLogger.instance.event(
          LogEvents.uiSystemPromptEditObserved,
          fields: {
            'state': LogValue.token('menu_selected'),
            'action': LogValue.token(value),
            'prompt': LogValue.ref(LogRef.rowId(promptId)),
            'promptKind': LogValue.token(promptKind),
          },
        );
        final action = switch (value) {
          'delete' => onDelete,
          'reset' => onReset,
          _ => null,
        };
        if (action == null) {
          AppLogger.instance.event(
            LogEvents.uiSystemPromptEditDegraded,
            fields: {
              'state': LogValue.token('handler_missing'),
              'action': LogValue.token(value),
              'prompt': LogValue.ref(LogRef.rowId(promptId)),
              'promptKind': LogValue.token(promptKind),
            },
          );
          return;
        }
        AppLogger.instance.event(
          LogEvents.uiSystemPromptEditTrace,
          fields: {
            'state': LogValue.token('dispatching'),
            'action': LogValue.token(value),
            'prompt': LogValue.ref(LogRef.rowId(promptId)),
            'promptKind': LogValue.token(promptKind),
          },
        );
        WidgetsBinding.instance.addPostFrameCallback((_) => action());
      },
      itemBuilder: (context) => [
        if (onReset != null)
          PopupMenuItem(
            value: 'reset',
            child: _MenuItem(
              icon: AppIcons.restoreOutlined,
              label: l10n.resetToDefault,
            ),
          ),
        if (onDelete != null)
          PopupMenuItem(
            value: 'delete',
            child: _MenuItem(
              icon: AppIcons.deleteOutline,
              label: l10n.delete,
              tone: context.chroma.danger,
            ),
          ),
      ],
    );
  }
}

class _MenuItem extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color? tone;

  const _MenuItem({required this.icon, required this.label, this.tone});

  @override
  Widget build(BuildContext context) {
    final color = tone ?? context.chroma.textPrimary;
    return Row(
      children: [
        Icon(icon, color: color, size: 16),
        const SizedBox(width: AppSpacing.s),
        Text(
          label,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 13.5,
            color: color,
          ),
        ),
      ],
    );
  }
}

class _EmptyState extends StatelessWidget {
  final VoidCallback onCreate;
  const _EmptyState({required this.onCreate});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: context.chroma.surface,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: context.chroma.borderSubtle,
                  width: 1,
                ),
              ),
              alignment: Alignment.center,
              child: Icon(
                AppIcons.psychologyOutlined,
                size: 28,
                color: context.chroma.textTertiary,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            Text(
              l10n.noSystemPrompts,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: context.chroma.textPrimary,
                height: 1.3,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: AppSpacing.xl),
            Interactive(
              style: InteractiveStyle.newChat,
              onTap: onCreate,
              semanticLabel: l10n.createOne,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(AppIcons.add, size: 16),
                  const SizedBox(width: AppSpacing.s),
                  Text(
                    l10n.createOne,
                    style: const TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                      letterSpacing: -0.135,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
