// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/utils/haptic_helper.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/circular_icon_button.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../domain/task_item.dart';
import '../providers/tasks_screen_providers.dart';
import 'task_labels.dart';

/// What a task row's menu asked for.
enum TaskRowAction {
  /// Open the editor.
  edit,

  /// Open the chat the agent made the task in.
  openChat,

  /// Delete the task (after confirming).
  delete,
}

/// One task on the Tasks screen: a check box, the title, and its due date,
/// priority, reminder and source chat. Tapping the row edits the task.
class TaskRow extends StatelessWidget {
  /// Creates a row.
  const TaskRow({
    super.key,
    required this.task,
    required this.now,
    required this.onToggle,
    required this.onAction,
    this.showDay = true,
  });

  /// The task shown.
  final TaskItem task;

  /// Whether the due line names the day. Off under a heading that already
  /// does (Today, Tomorrow, a weekday), where only a time is left to say.
  final bool showDay;

  /// The presentation clock, for relative dates and overdue state.
  final DateTime now;

  /// Complete or reopen the task.
  final VoidCallback onToggle;

  /// A row or menu action.
  final ValueChanged<TaskRowAction> onAction;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final done = task.status == TaskStatus.done;
    final overdue = isTaskOverdue(task, now);
    final notes = task.notes?.trim();
    return Semantics(
      container: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onLongPressStart: (details) =>
            _showMenu(context, details.globalPosition),
        onSecondaryTapDown: (details) =>
            _showMenu(context, details.globalPosition),
        child: Interactive(
          style: InteractiveStyle.settingsRow,
          onTap: () => onAction(TaskRowAction.edit),
          semanticLabel: task.title,
          padding: const EdgeInsetsDirectional.fromSTEB(
            AppSpacing.xs,
            AppSpacing.xs,
            AppSpacing.xs,
            AppSpacing.xs,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TaskCheckBox(
                checked: done,
                priority: task.priority,
                label: done
                    ? l10n.runtimeTasksMarkOpen(task.title)
                    : l10n.runtimeTasksMarkDone(task.title),
                onTap: onToggle,
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        task.title,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.rowTitle.copyWith(
                          color: done
                              ? chroma.textTertiary
                              : chroma.textPrimary,
                          decoration: done ? TextDecoration.lineThrough : null,
                          decorationColor: chroma.textTertiary,
                        ),
                      ),
                      if (notes != null && notes.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          notes.split('\n').first,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.supporting.copyWith(
                            color: chroma.textTertiary,
                          ),
                        ),
                      ],
                      _TaskMeta(
                        task: task,
                        now: now,
                        showDay: showDay,
                        overdue: overdue,
                        done: done,
                        onOpenChat: () => onAction(TaskRowAction.openChat),
                      ),
                    ],
                  ),
                ),
              ),
              _MoreButton(
                onPressed: (position) => _showMenu(context, position),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showMenu(BuildContext context, Offset position) async {
    final l10n = AppLocalizations.of(context)!;
    HapticHelper.selection();
    final selected = await showAppMenu<TaskRowAction>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx + 1,
        position.dy + 1,
      ),
      items: [
        _menuItem(
          context,
          TaskRowAction.edit,
          AppIcons.editOutlined,
          l10n.edit,
        ),
        if (task.sourceConversationId != null)
          _menuItem(
            context,
            TaskRowAction.openChat,
            AppIcons.chatBubbleOutline,
            l10n.runtimeTasksOpenSourceChat,
          ),
        const PopupMenuDivider(),
        _menuItem(
          context,
          TaskRowAction.delete,
          AppIcons.deleteOutline,
          l10n.delete,
          danger: true,
        ),
      ],
    );
    if (selected != null) onAction(selected);
  }

  PopupMenuItem<TaskRowAction> _menuItem(
    BuildContext context,
    TaskRowAction value,
    IconData icon,
    String label, {
    bool danger = false,
  }) {
    final chroma = context.chroma;
    final color = danger ? chroma.danger : chroma.textPrimary;
    return PopupMenuItem<TaskRowAction>(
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
                color: color,
                fontSize: 14,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The Open Rail square check box, inside a 44-pixel target.
///
/// An open task's box border carries its priority (high = danger, medium =
/// warning), so urgency reads before the title does.
class TaskCheckBox extends StatelessWidget {
  /// Creates a check box.
  const TaskCheckBox({
    super.key,
    required this.checked,
    required this.priority,
    required this.label,
    required this.onTap,
  });

  /// Whether the task is done.
  final bool checked;

  /// The task's priority, shown on the unchecked border.
  final TaskPriority priority;

  /// Spoken action, e.g. "Mark “Pay rent” done".
  final String label;

  /// Toggles the task.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final border = switch (priority) {
      TaskPriority.high => chroma.danger,
      TaskPriority.medium => chroma.warning,
      _ => chroma.borderStrong,
    };
    final duration = AppMotion.accessible(context, AppMotion.fast);
    // A container, so the row's own button semantics cannot swallow it.
    return Semantics(
      container: true,
      button: true,
      checked: checked,
      onTap: onTap,
      label: label,
      excludeSemantics: true,
      child: Tooltip(
        message: label,
        child: InkResponse(
          onTap: onTap,
          radius: 22,
          child: SizedBox.square(
            dimension: 44,
            child: Center(
              child: AnimatedContainer(
                duration: duration,
                curve: AppMotion.easeOut,
                width: 20,
                height: 20,
                decoration: BoxDecoration(
                  color: checked ? chroma.accent : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: checked ? chroma.accent : border,
                    width: 1.5,
                  ),
                ),
                child: AnimatedOpacity(
                  duration: duration,
                  opacity: checked ? 1 : 0,
                  child: Icon(AppIcons.check, size: 14, color: chroma.onAccent),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TaskMeta extends ConsumerWidget {
  const _TaskMeta({
    required this.task,
    required this.now,
    required this.showDay,
    required this.overdue,
    required this.done,
    required this.onOpenChat,
  });

  final TaskItem task;
  final DateTime now;
  final bool showDay;
  final bool overdue;
  final bool done;
  final VoidCallback onOpenChat;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final items = <Widget>[];
    if (done && task.completedAt != null) {
      items.add(
        _MetaItem(
          icon: AppIcons.checkCircleOutline,
          label: l10n.runtimeTasksCompletedOn(
            taskDayLabel(context, task.completedAt!, now),
          ),
          color: chroma.textTertiary,
        ),
      );
    } else if (task.dueAt != null && (showDay || !task.allDay)) {
      items.add(
        _MetaItem(
          icon: showDay ? AppIcons.calendarToday : AppIcons.schedule,
          label: showDay
              ? taskDueLabel(context, task, now)
              : taskTimeLabel(context, task.dueAt!),
          color: overdue ? chroma.danger : chroma.textTertiary,
          semanticPrefix: overdue
              ? l10n.runtimeTasksSectionOverdue
              : l10n.runtimeTasksDue,
        ),
      );
    }
    if (task.priority != TaskPriority.none && !done) {
      items.add(
        _MetaItem(
          icon: AppIcons.flagOutlined,
          label: taskPriorityLabel(l10n, task.priority),
          color: switch (task.priority) {
            TaskPriority.high => chroma.danger,
            TaskPriority.medium => chroma.warning,
            _ => chroma.textTertiary,
          },
        ),
      );
    }
    final remindAt = task.remindAt;
    if (remindAt != null && !done && remindAt.isAfter(now)) {
      items.add(
        _MetaItem(
          icon: AppIcons.notifications,
          label: localDay(remindAt) == localDay(now)
              ? taskTimeLabel(context, remindAt)
              : taskMomentLabel(context, remindAt, now),
          color: chroma.textTertiary,
          semanticPrefix: l10n.runtimeTasksReminder,
        ),
      );
    }
    final sourceId = task.sourceConversationId;
    if (sourceId != null) {
      final title = ref
          .watch(liveConversationProvider(sourceId))
          .whenOrNull(data: (conversation) => conversation?.title);
      items.add(
        _SourceChatLink(
          label: title == null || title.trim().isEmpty
              ? l10n.runtimeTasksFromChat
              : l10n.runtimeTasksFromChatNamed(title.trim()),
          onTap: onOpenChat,
        ),
      );
    }
    if (items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.xs),
      child: Wrap(
        spacing: AppSpacing.m,
        runSpacing: 2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: items,
      ),
    );
  }
}

class _MetaItem extends StatelessWidget {
  const _MetaItem({
    required this.icon,
    required this.label,
    required this.color,
    this.semanticPrefix,
  });

  final IconData icon;
  final String label;
  final Color color;
  final String? semanticPrefix;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: semanticPrefix == null ? label : '$semanticPrefix: $label',
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: color),
          const SizedBox(width: AppSpacing.xs),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.supporting.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }
}

class _SourceChatLink extends StatelessWidget {
  const _SourceChatLink({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Semantics(
      container: true,
      link: true,
      child: Interactive(
        style: InteractiveStyle.action,
        onTap: onTap,
        semanticLabel: label,
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 260),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                AppIcons.chatBubbleOutline,
                size: 13,
                color: chroma.accentInk,
              ),
              const SizedBox(width: AppSpacing.xs),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: chroma.accentInk,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MoreButton extends StatelessWidget {
  const _MoreButton({required this.onPressed});

  final ValueChanged<Offset> onPressed;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Builder(
      builder: (buttonContext) => CircularIconButton(
        icon: AppIcons.moreVert,
        tooltip: l10n.runtimeTasksMoreActions,
        onPressed: () {
          final box = buttonContext.findRenderObject() as RenderBox?;
          final origin = box == null
              ? Offset.zero
              : box.localToGlobal(box.size.bottomRight(Offset.zero));
          onPressed(origin);
        },
      ),
    );
  }
}
