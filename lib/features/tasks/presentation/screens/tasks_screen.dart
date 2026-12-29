// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/circular_icon_button.dart';
import '../../../../shared/widgets/open_rail/kit/empty_state.dart';
import '../../../../shared/widgets/open_rail/kit/pill_segmented.dart';
import '../../../chat/presentation/desktop/sidebar_toggle.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../domain/task_item.dart';
import '../providers/tasks_screen_providers.dart';
import '../task_actions.dart';
import '../widgets/task_editor_sheet.dart';
import '../widgets/task_labels.dart';
import '../widgets/task_row.dart';

/// The user's personal to-do list (agent runtime v2).
///
/// Today, Upcoming and Done over one live `Tasks` table: a task the agent's
/// `tasks` tool writes in any chat appears here immediately, with a link
/// back to that chat.
class TasksScreen extends ConsumerStatefulWidget {
  /// Creates the screen, opened on [initialView].
  const TasksScreen({super.key, this.initialView = TasksView.today});

  /// The list shown first.
  final TasksView initialView;

  /// Key of the quick-add field.
  static const quickAddKey = ValueKey('runtimeTasks.quickAdd');

  /// Key of the header "New task" action.
  static const newTaskKey = ValueKey('runtimeTasks.newTask');

  @override
  ConsumerState<TasksScreen> createState() => _TasksScreenState();
}

class _TasksScreenState extends ConsumerState<TasksScreen> {
  late TasksView _view = widget.initialView;
  final _quickAdd = TextEditingController();
  final _quickAddFocus = FocusNode();
  bool _adding = false;
  TaskCursor? _after;
  DateTime? _pageDay;
  final _previous = <TaskCursor?>[];

  @override
  void dispose() {
    _quickAdd.dispose();
    _quickAddFocus.dispose();
    super.dispose();
  }

  DateTime? _presetDue() =>
      _view == TasksView.today ? localDay(ref.read(chatNowProvider)) : null;

  Future<void> _submitQuickAdd() async {
    final title = _quickAdd.text.trim();
    if (title.isEmpty || _adding) return;
    setState(() => _adding = true);
    final due = _presetDue();
    final outcome = await applyUserTaskOperations(context, ref, [
      TaskCreate(title: title, dueAt: due, allDay: due != null),
    ], action: 'create');
    if (!mounted) return;
    setState(() => _adding = false);
    if (outcome != null) {
      _quickAdd.clear();
      _quickAddFocus.requestFocus();
    }
  }

  Future<void> _onRowAction(TaskItem task, TaskRowAction action) async {
    switch (action) {
      case TaskRowAction.edit:
        await showTaskEditor(context, task: task);
      case TaskRowAction.openChat:
        final id = task.sourceConversationId;
        if (id != null) await context.pushRoute<void>(ChatRoute(id));
      case TaskRowAction.delete:
        if (!await confirmTaskDelete(context, task) || !mounted) return;
        await applyUserTaskOperations(context, ref, [
          TaskDelete(task.uuid),
        ], action: 'delete');
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final now = ref.watch(chatNowProvider);
    final day = localDay(now);
    if (_pageDay != day) {
      _pageDay = day;
      _after = null;
      _previous.clear();
    }
    final request = (view: _view, day: day, after: _after);
    final source = ref.watch(taskPageProvider(request));
    final expandSidebar = SidebarExpandScope.of(context);
    final keepBackButton =
        expandSidebar != null &&
        ModalRoute.of(context)?.impliesAppBarDismissal == true;

    return SettingsScaffold(
      title: l10n.runtimeTasksTitle,
      leadingWidth: keepBackButton ? AppLayout.hitTarget * 2 : null,
      leading: expandSidebar == null
          ? null
          : keepBackButton
          ? Row(
              children: [
                expandSidebar,
                const SizedBox.square(
                  dimension: AppLayout.hitTarget,
                  child: BackButton(),
                ),
              ],
            )
          : Center(child: expandSidebar),
      actions: [
        CircularIconButton(
          key: TasksScreen.newTaskKey,
          icon: AppIcons.add,
          tooltip: l10n.runtimeTasksNewTitle,
          onPressed: () => showTaskEditor(context, initialDue: _presetDue()),
        ),
        const SizedBox(width: AppSpacing.xs),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.m,
              AppSpacing.l,
              AppSpacing.s,
            ),
            child: PillSegmented<TasksView>(
              segments: [
                PillSegment(
                  value: TasksView.today,
                  label: l10n.today,
                  icon: AppIcons.calendarToday,
                ),
                PillSegment(
                  value: TasksView.upcoming,
                  label: l10n.runtimeTasksViewUpcoming,
                  icon: AppIcons.calendarMonth,
                ),
                PillSegment(
                  value: TasksView.done,
                  label: l10n.runtimeTasksViewDone,
                  icon: AppIcons.checkCircleOutline,
                ),
              ],
              value: _view,
              onChanged: (view) => setState(() {
                _view = view;
                _after = null;
                _previous.clear();
              }),
            ),
          ),
          if (_view != TasksView.done)
            _QuickAddField(
              controller: _quickAdd,
              focusNode: _quickAddFocus,
              busy: _adding,
              hint: _view == TasksView.today
                  ? l10n.runtimeTasksQuickAddToday
                  : l10n.runtimeTasksQuickAdd,
              onSubmit: _submitQuickAdd,
            ),
          Expanded(
            child: source.view(
              data: (page) {
                final tasks = page.items;
                final sections = taskSections(
                  view: _view,
                  open: _view == TasksView.done ? const [] : tasks,
                  done: _view == TasksView.done ? tasks : const [],
                  now: now,
                );
                return Column(
                  children: [
                    Expanded(
                      child: sections.isEmpty
                          ? _EmptyView(view: _view)
                          : _TaskSectionList(
                              sections: sections,
                              now: now,
                              onToggle: (task) =>
                                  toggleTaskDone(context, ref, task),
                              onAction: _onRowAction,
                            ),
                    ),
                    if (_previous.isNotEmpty || page.hasMore)
                      Padding(
                        padding: const EdgeInsets.all(AppSpacing.s),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            TextButton(
                              key: const ValueKey('runtimeTasks.previousPage'),
                              style: TextButton.styleFrom(
                                minimumSize: const Size(
                                  AppLayout.hitTarget,
                                  AppLayout.hitTarget,
                                ),
                              ),
                              onPressed: _previous.isEmpty
                                  ? null
                                  : () => setState(
                                      () => _after = _previous.removeLast(),
                                    ),
                              child: Text(l10n.back),
                            ),
                            TextButton(
                              key: const ValueKey('runtimeTasks.nextPage'),
                              style: TextButton.styleFrom(
                                minimumSize: const Size(
                                  AppLayout.hitTarget,
                                  AppLayout.hitTarget,
                                ),
                              ),
                              onPressed: !page.hasMore
                                  ? null
                                  : () => setState(() {
                                      _previous.add(_after);
                                      _after = page.next;
                                    }),
                              child: Text(l10n.next),
                            ),
                          ],
                        ),
                      ),
                  ],
                );
              },
              loading: () => Center(
                child: CircularProgressIndicator(color: chroma.accent),
              ),
              event: LogEvents.agentRuntimeTasksListDegraded,
              style: AsyncErrorStyle.panel,
              onRetry: () {
                ref.invalidate(taskPageProvider(request));
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _TaskSectionList extends StatelessWidget {
  const _TaskSectionList({
    required this.sections,
    required this.now,
    required this.onToggle,
    required this.onAction,
  });

  final List<TaskSection> sections;
  final DateTime now;
  final ValueChanged<TaskItem> onToggle;
  final void Function(TaskItem task, TaskRowAction action) onAction;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: EdgeInsets.only(
        bottom: AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
      ),
      children: [
        for (final section in sections) ...[
          _SectionHeader(
            label: taskSectionLabel(context, section, now),
            count: section.tasks.length,
            danger: section.kind == TaskSectionKind.overdue,
          ),
          SettingsCard(
            children: [
              for (var i = 0; i < section.tasks.length; i++)
                TaskRow(
                  key: ValueKey('runtimeTasks.row.${section.tasks[i].uuid}'),
                  task: section.tasks[i],
                  now: now,
                  showDay: switch (section.kind) {
                    TaskSectionKind.today ||
                    TaskSectionKind.tomorrow ||
                    TaskSectionKind.day => false,
                    _ => true,
                  },
                  onToggle: () => onToggle(section.tasks[i]),
                  onAction: (action) => onAction(section.tasks[i], action),
                ),
            ],
          ),
        ],
      ],
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.label,
    required this.count,
    this.danger = false,
  });

  final String label;
  final int count;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Semantics(
      header: true,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          AppSpacing.l,
          18,
          AppSpacing.l,
          AppSpacing.s,
        ),
        child: Text(
          '${label.toUpperCase()} · $count',
          style: AppTypography.sectionHeader.copyWith(
            color: danger ? chroma.danger : chroma.textTertiary,
          ),
        ),
      ),
    );
  }
}

class _QuickAddField extends StatefulWidget {
  const _QuickAddField({
    required this.controller,
    required this.focusNode,
    required this.busy,
    required this.hint,
    required this.onSubmit,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool busy;
  final String hint;
  final VoidCallback onSubmit;

  @override
  State<_QuickAddField> createState() => _QuickAddFieldState();
}

class _QuickAddFieldState extends State<_QuickAddField> {
  @override
  void initState() {
    super.initState();
    widget.focusNode.addListener(_refresh);
    widget.controller.addListener(_refresh);
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_refresh);
    widget.controller.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final focused = widget.focusNode.hasFocus;
    final hasText = widget.controller.text.trim().isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        AppSpacing.xs,
        AppSpacing.l,
        AppSpacing.xs,
      ),
      // Open Rail search-field chrome: surface, 12 px corners, and an accent
      // border with a 4 px accent ring while focused.
      child: AnimatedContainer(
        duration: AppMotion.accessible(context, AppMotion.fast),
        constraints: const BoxConstraints(minHeight: AppLayout.hitTarget),
        padding: const EdgeInsetsDirectional.only(
          start: AppSpacing.m,
          end: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: chroma.surface,
          borderRadius: BorderRadius.circular(AppRadius.button),
          border: Border.all(
            color: focused ? chroma.accent : chroma.borderSubtle,
          ),
          boxShadow: focused
              ? [BoxShadow(color: chroma.accentContainer, spreadRadius: 4)]
              : null,
        ),
        child: Row(
          children: [
            Icon(AppIcons.add, size: 18, color: chroma.textTertiary),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: TextField(
                key: TasksScreen.quickAddKey,
                controller: widget.controller,
                focusNode: widget.focusNode,
                enabled: !widget.busy,
                textInputAction: TextInputAction.done,
                textCapitalization: TextCapitalization.sentences,
                maxLength: 500,
                cursorColor: chroma.accent,
                onSubmitted: (_) => widget.onSubmit(),
                style: AppTypography.controlValue.copyWith(
                  color: chroma.textPrimary,
                  fontSize: 14,
                ),
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  disabledBorder: InputBorder.none,
                  filled: false,
                  counterText: '',
                  contentPadding: const EdgeInsets.symmetric(vertical: 12),
                  hintText: widget.hint,
                  hintStyle: AppTypography.controlValue.copyWith(
                    color: chroma.textTertiary,
                    fontSize: 14,
                  ),
                ),
              ),
            ),
            if (hasText)
              Tooltip(
                message: l10n.runtimeTasksAdd,
                excludeFromSemantics: true,
                // The whole 44 px square takes the tap, not only the 36 px
                // button drawn inside it.
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  excludeFromSemantics: true,
                  onTap: widget.busy ? null : widget.onSubmit,
                  child: SizedBox.square(
                    dimension: AppLayout.hitTarget,
                    child: Center(
                      child: Interactive(
                        style: InteractiveStyle.primary,
                        enabled: !widget.busy,
                        onTap: widget.onSubmit,
                        semanticLabel: l10n.runtimeTasksAdd,
                        child: const Icon(AppIcons.arrowUpward, size: 18),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _EmptyView extends StatelessWidget {
  const _EmptyView({required this.view});

  final TasksView view;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final (title, message) = switch (view) {
      TasksView.today => (
        l10n.runtimeTasksEmptyTodayTitle,
        l10n.runtimeTasksEmptyTodayBody,
      ),
      TasksView.upcoming => (
        l10n.runtimeTasksEmptyUpcomingTitle,
        l10n.runtimeTasksEmptyUpcomingBody,
      ),
      TasksView.done => (
        l10n.runtimeTasksEmptyDoneTitle,
        l10n.runtimeTasksEmptyDoneBody,
      ),
    };
    return SingleChildScrollView(
      child: OpenRailEmptyState(title: title, message: message, logo: 48),
    );
  }
}
