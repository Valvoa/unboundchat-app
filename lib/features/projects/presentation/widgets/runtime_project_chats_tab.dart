// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' show ConversationKind;
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/empty_state.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../../shared/widgets/open_rail/kit/sheet_header.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../../chat/presentation/widgets/conversation_actions.dart';
import '../../../chat/presentation/widgets/conversation_icon.dart';
import '../../../chat/presentation/widgets/conversation_row.dart';
import '../providers/project_providers.dart';
import '../providers/runtime_project_providers.dart';
import 'runtime_project_dialogs.dart';

/// A project's chats: the list, "New chat" and "Add chats".
class RuntimeProjectChatsTab extends ConsumerWidget {
  /// Creates the tab.
  const RuntimeProjectChatsTab({
    super.key,
    required this.project,
    required this.onNewChat,
  });

  /// The project.
  final Project project;

  /// Starts a chat in the project.
  final VoidCallback onNewChat;

  /// Key of the "Add chats" action.
  static const addChatsKey = ValueKey('runtimeProjects.chats.add');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final chats = ref.watch(runtimeProjectChatsProvider(project.id));
    return chats.view(
      data: (conversations) => ListView(
        padding: EdgeInsets.only(
          bottom: AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.xs,
              AppSpacing.l,
              AppSpacing.s,
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final note = Text(
                  l10n.runtimeProjectsChatsNote,
                  style: AppTypography.note.copyWith(
                    color: chroma.textTertiary,
                  ),
                );
                final add = PillChip(
                  key: addChatsKey,
                  icon: AppIcons.driveFileMove,
                  label: l10n.runtimeProjectsAddChats,
                  onTap: () => _showAddChats(context, project),
                );
                // Side by side when there is room; stacked on a narrow
                // phone or with large text, so neither squeezes the other.
                final scale = MediaQuery.textScalerOf(context).scale(1);
                if (constraints.maxWidth / scale < 360) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      note,
                      const SizedBox(height: AppSpacing.xs),
                      // An extreme translation shrinks instead of clipping.
                      FittedBox(fit: BoxFit.scaleDown, child: add),
                    ],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: note),
                    const SizedBox(width: AppSpacing.s),
                    add,
                  ],
                );
              },
            ),
          ),
          if (conversations.isEmpty)
            _EmptyChats(onNewChat: onNewChat)
          else
            for (final conversation in conversations)
              ConversationRow(
                key: ValueKey('runtimeProjects.chat.${conversation.id}'),
                conversation: conversation,
                onTap: () =>
                    context.pushRoute<void>(ChatRoute(conversation.id)),
                onContextMenu: (position) => showConversationContextMenu(
                  context,
                  ref,
                  position,
                  conversation,
                  l10n,
                ),
                onDelete: () async {
                  final deleted = await runGuardedAction<bool>(
                    context,
                    event: LogEvents.chatConversationDeleteFailed,
                    within: InteractionBudgets.storage,
                    failureMessage: (l10n) => l10n.failedToDeleteConversations,
                    action: () async {
                      await deleteConversation(
                        context,
                        ref,
                        conversation,
                        l10n,
                      );
                      return true;
                    },
                  );
                  return deleted ?? false;
                },
              ),
        ],
      ),
      loading: () =>
          Center(child: CircularProgressIndicator(color: chroma.accent)),
      event: LogEvents.agentRuntimeProjectsListDegraded,
      style: AsyncErrorStyle.panel,
      onRetry: () => ref.invalidate(runtimeProjectChatsProvider(project.id)),
    );
  }

  Future<void> _showAddChats(BuildContext context, Project project) {
    return showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _AddChatsSheet(project: project),
    );
  }
}

class _EmptyChats extends StatelessWidget {
  const _EmptyChats({required this.onNewChat});

  final VoidCallback onNewChat;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return OpenRailEmptyState(
      title: l10n.runtimeProjectsChatsEmptyTitle,
      message: l10n.runtimeProjectsChatsEmptyBody,
      logo: 48,
      action: CtaButton(
        label: l10n.runtimeProjectsNewChat,
        icon: AppIcons.add,
        variant: CtaVariant.secondary,
        onPressed: onNewChat,
      ),
    );
  }
}

/// Lists local chats outside this project; tapping one moves it in. The sheet
/// stays open so several chats can be gathered at once.
class _AddChatsSheet extends ConsumerStatefulWidget {
  const _AddChatsSheet({required this.project});

  final Project project;

  @override
  ConsumerState<_AddChatsSheet> createState() => _AddChatsSheetState();
}

class _AddChatsSheetState extends ConsumerState<_AddChatsSheet> {
  final _query = TextEditingController();

  @override
  void initState() {
    super.initState();
    _query.addListener(_refresh);
  }

  @override
  void dispose() {
    _query.removeListener(_refresh);
    _query.dispose();
    super.dispose();
  }

  void _refresh() => setState(() {});

  Future<void> _add(Conversation conversation) async {
    final l10n = AppLocalizations.of(context)!;
    final moved = await runProjectAction(context, 'move_chat', () async {
      await ref
          .read(runtimeProjectActionsProvider)
          .moveChat(conversation.id, widget.project.id);
      return true;
    });
    if (moved == true && mounted) {
      AppFeedback.success(
        context,
        l10n.runtimeProjectsChatMoved(widget.project.name),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final projects = {
      for (final project in ref.watch(projectsProvider).value ?? const [])
        project.id: project,
    };
    final query = _query.text.trim().toLowerCase();
    // conversationsProvider is already ordered by last activity.
    final candidates = (ref.watch(conversationsProvider).value ?? const [])
        .where(
          (conversation) =>
              conversation.kind == ConversationKind.local &&
              conversation.projectId != widget.project.id &&
              (query.isEmpty ||
                  conversation.title.toLowerCase().contains(query)),
        )
        .toList();
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.8,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OpenRailSheetHeader(
            title: l10n.runtimeProjectsAddChatsTitle(widget.project.name),
            closeLabel: l10n.close,
            onClose: () => Navigator.pop(context),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.xs,
              AppSpacing.l,
              AppSpacing.s,
            ),
            child: _SearchField(
              controller: _query,
              hint: l10n.runtimeProjectsSearchChats,
            ),
          ),
          Flexible(
            child: candidates.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(AppSpacing.xl),
                    child: Text(
                      l10n.runtimeProjectsNoOtherChats,
                      textAlign: TextAlign.center,
                      style: AppTypography.supporting.copyWith(
                        color: chroma.textTertiary,
                        fontSize: 13,
                      ),
                    ),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    itemCount: candidates.length,
                    itemBuilder: (context, index) {
                      final conversation = candidates[index];
                      final current = conversation.projectId == null
                          ? null
                          : projects[conversation.projectId];
                      final title = conversation.title.trim().isEmpty
                          ? l10n.untitled
                          : conversation.title;
                      return Interactive(
                        style: InteractiveStyle.row,
                        onTap: () => _add(conversation),
                        semanticLabel: l10n.runtimeProjectsAddChatLabel(title),
                        child: Row(
                          children: [
                            ConversationIconTile(
                              raw: conversation.emoji,
                              size: 32,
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
                                    style: AppTypography.rowTitleDense.copyWith(
                                      color: chroma.textPrimary,
                                    ),
                                  ),
                                  if (current != null)
                                    Text(
                                      l10n.runtimeProjectsChatInProject(
                                        current.name,
                                      ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: AppTypography.supporting.copyWith(
                                        color: chroma.textTertiary,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            Icon(
                              AppIcons.add,
                              size: 18,
                              color: chroma.accentInk,
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
          const SizedBox(height: AppSpacing.s),
        ],
      ),
    );
  }
}

/// The Open Rail search field: 40 px tall, 12 px corners, and an accent
/// border with a 4 px accent ring while focused.
class _SearchField extends StatefulWidget {
  const _SearchField({required this.controller, required this.hint});

  final TextEditingController controller;
  final String hint;

  @override
  State<_SearchField> createState() => _SearchFieldState();
}

class _SearchFieldState extends State<_SearchField> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(_refresh);
  }

  @override
  void dispose() {
    _focus.removeListener(_refresh);
    _focus.dispose();
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final focused = _focus.hasFocus;
    return AnimatedContainer(
      duration: AppMotion.accessible(context, AppMotion.fast),
      constraints: const BoxConstraints(minHeight: 40),
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.m),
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
          Icon(AppIcons.search, size: 18, color: chroma.textTertiary),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: TextField(
              controller: widget.controller,
              focusNode: _focus,
              cursorColor: chroma.accent,
              style: AppTypography.controlValue.copyWith(
                fontSize: 14,
                color: chroma.textPrimary,
              ),
              decoration: InputDecoration(
                isDense: true,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                filled: false,
                contentPadding: const EdgeInsets.symmetric(vertical: 11),
                hintText: widget.hint,
                hintStyle: AppTypography.controlValue.copyWith(
                  fontSize: 14,
                  color: chroma.textTertiary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
