// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/circular_icon_button.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../providers/runtime_project_providers.dart';
import 'project_editor_dialog.dart';

/// Runs a project action as the user, with a bounded deadline, one log line
/// on failure and visible feedback.
Future<T?> runProjectAction<T>(
  BuildContext context,
  String action,
  Future<T> Function() run,
) {
  return runGuardedAction<T>(
    context,
    event: LogEvents.agentRuntimeProjectsActionFailed,
    within: InteractionBudgets.longOperation,
    fields: {'action': LogValue.token(action)},
    failureMessage: (l10n) => l10n.runtimeProjectsActionFailed,
    action: run,
  );
}

/// Creates a project through the project editor. Returns it, or null.
Future<Project?> createRuntimeProject(
  BuildContext context,
  WidgetRef ref,
) async {
  final result = await showProjectEditor(context);
  if (result == null || !context.mounted) return null;
  return runProjectAction(
    context,
    'create',
    () => ref
        .read(runtimeProjectActionsProvider)
        .create(name: result['name'] ?? '', icon: result['icon']),
  );
}

/// Renames [project] and changes its icon through the project editor.
Future<void> editRuntimeProject(
  BuildContext context,
  WidgetRef ref,
  Project project,
) async {
  final result = await showProjectEditor(context, project: project);
  if (result == null || !context.mounted) return;
  await runProjectAction(
    context,
    'rename',
    () => ref
        .read(runtimeProjectActionsProvider)
        .update(project.id, name: result['name'], icon: result['icon']),
  );
}

/// Confirms and deletes [project], saying what happens to its chats and
/// files. Returns whether it was deleted.
Future<bool> deleteRuntimeProject(
  BuildContext context,
  WidgetRef ref,
  Project project, {
  required int chatCount,
  required int fileCount,
}) async {
  final authoritativeFileCount = await runProjectAction(
    context,
    'count_delete',
    () => ref
        .read(runtimeProjectActionsProvider)
        .countFilesForDeletion(project.id),
  );
  if (authoritativeFileCount == null || !context.mounted) return false;
  final l10n = AppLocalizations.of(context)!;
  final confirmed = await showAppDialog<bool>(
    context: context,
    builder: (dialogContext) {
      final chroma = dialogContext.chroma;
      final style = AppTypography.supporting.copyWith(
        color: chroma.textSecondary,
        fontSize: 14,
        height: 1.5,
      );
      return AppDialog(
        icon: AppIcons.deleteOutline,
        iconColor: chroma.danger,
        title: l10n.runtimeProjectsDeleteTitle(project.name),
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            _Consequence(
              icon: AppIcons.chatBubbleOutline,
              text: l10n.runtimeProjectsDeleteChats(chatCount),
              style: style,
            ),
            const SizedBox(height: 10),
            _Consequence(
              icon: AppIcons.deleteOutline,
              text: l10n.runtimeProjectsDeleteFiles(authoritativeFileCount),
              style: style.copyWith(color: chroma.danger),
              iconColor: chroma.danger,
            ),
          ],
        ),
        actions: [
          AppDialogButton(
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(dialogContext, false),
          ),
          AppDialogButton(
            label: l10n.runtimeProjectsDelete,
            variant: AppDialogButtonVariant.destructive,
            onPressed: () => Navigator.pop(dialogContext, true),
          ),
        ],
      );
    },
  );
  if (confirmed != true || !context.mounted) return false;
  final done = await runProjectAction(context, 'delete', () async {
    return ref
        .read(runtimeProjectActionsProvider)
        .delete(project.id, expectedFileCount: authoritativeFileCount);
  });
  if (done == true && context.mounted) {
    AppFeedback.success(context, l10n.runtimeProjectsDeleted(project.name));
  }
  return done == true;
}

class _Consequence extends StatelessWidget {
  const _Consequence({
    required this.icon,
    required this.text,
    required this.style,
    this.iconColor,
  });

  final IconData icon;
  final String text;
  final TextStyle style;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(
            icon,
            size: 16,
            color: iconColor ?? context.chroma.textTertiary,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(child: Text(text, style: style)),
      ],
    );
  }
}

/// The ⋮ menu of a project: rename and icon, delete.
class RuntimeProjectMenuButton extends ConsumerWidget {
  /// Creates the button.
  const RuntimeProjectMenuButton({
    super.key,
    required this.project,
    required this.chatCount,
    required this.fileCount,
    this.onDeleted,
  });

  /// The project.
  final Project project;

  /// Chats in it, for the delete confirmation.
  final int chatCount;

  /// Files in it, for the delete confirmation.
  final int fileCount;

  /// Called after the project was deleted.
  final VoidCallback? onDeleted;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return Builder(
      builder: (buttonContext) => CircularIconButton(
        icon: AppIcons.moreVert,
        tooltip: l10n.runtimeProjectsMoreActions(project.name),
        onPressed: () async {
          final box = buttonContext.findRenderObject() as RenderBox?;
          final origin = box == null
              ? Offset.zero
              : box.localToGlobal(box.size.bottomRight(Offset.zero));
          final selected = await showAppMenu<String>(
            context: context,
            position: RelativeRect.fromLTRB(
              origin.dx,
              origin.dy,
              origin.dx + 1,
              origin.dy + 1,
            ),
            items: [
              _item(
                context,
                'edit',
                AppIcons.editOutlined,
                l10n.runtimeProjectsRename,
              ),
              const PopupMenuDivider(),
              _item(
                context,
                'delete',
                AppIcons.deleteOutline,
                l10n.runtimeProjectsDelete,
                danger: true,
              ),
            ],
          );
          if (!context.mounted) return;
          switch (selected) {
            case 'edit':
              await editRuntimeProject(context, ref, project);
            case 'delete':
              final deleted = await deleteRuntimeProject(
                context,
                ref,
                project,
                chatCount: chatCount,
                fileCount: fileCount,
              );
              if (deleted) onDeleted?.call();
          }
        },
      ),
    );
  }

  PopupMenuItem<String> _item(
    BuildContext context,
    String value,
    IconData icon,
    String label, {
    bool danger = false,
  }) {
    final chroma = context.chroma;
    return PopupMenuItem(
      value: value,
      child: Row(
        children: [
          Icon(
            icon,
            size: 20,
            color: danger ? chroma.danger : chroma.textSecondary,
          ),
          const SizedBox(width: AppSpacing.m),
          Flexible(
            child: Text(
              label,
              style: AppTypography.controlValue.copyWith(
                fontSize: 14,
                color: danger ? chroma.danger : chroma.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
