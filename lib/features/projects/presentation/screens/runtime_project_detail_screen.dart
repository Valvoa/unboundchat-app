// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../../workspace/presentation/widgets/workspace_browser_view.dart';
import '../providers/project_providers.dart';
import '../providers/runtime_project_providers.dart';
import '../widgets/runtime_project_chats_tab.dart';
import '../widgets/runtime_project_dialogs.dart';
import '../widgets/runtime_project_instructions_tab.dart';
import '../widgets/runtime_project_skills_tab.dart';
import '../widgets/runtime_project_tile.dart';

/// The four parts of a project.
enum RuntimeProjectTab {
  /// The project's chats.
  chats,

  /// Its files (`/project`).
  files,

  /// Its instructions (`/project/AGENTS.md`).
  instructions,

  /// Its skills (`/project/.skills`), read-only.
  skills,
}

/// One project: its chats, files, instructions and skills.
class RuntimeProjectDetailScreen extends ConsumerStatefulWidget {
  /// Creates the screen.
  const RuntimeProjectDetailScreen({
    super.key,
    required this.projectId,
    this.initialTab = RuntimeProjectTab.chats,
  });

  /// The project shown.
  final int projectId;

  /// The tab shown first.
  final RuntimeProjectTab initialTab;

  /// Key of the "New chat" action.
  static const newChatKey = ValueKey('runtimeProjects.detail.newChat');

  @override
  ConsumerState<RuntimeProjectDetailScreen> createState() =>
      _RuntimeProjectDetailScreenState();
}

class _RuntimeProjectDetailScreenState
    extends ConsumerState<RuntimeProjectDetailScreen> {
  late RuntimeProjectTab _tab = widget.initialTab;

  void _newChat() {
    context.pushRoute<void>(NewChatRoute(initialProjectId: widget.projectId));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final projectAsync = ref.watch(projectByIdProvider(widget.projectId));
    final project = projectAsync.value;
    return SettingsScaffold(
      // The body header carries the full name; the bar says where you are.
      title: l10n.runtimeProjectsDetailTitle,
      actions: [
        if (project != null)
          RuntimeProjectMenuButton(
            project: project,
            chatCount:
                ref.watch(projectConversationCountProvider(project.id)).value ??
                0,
            fileCount:
                ref.watch(projectFileCountsProvider).value?[project.id] ?? 0,
            onDeleted: () {
              if (mounted) Navigator.of(context).maybePop();
            },
          ),
        const SizedBox(width: AppSpacing.xs),
      ],
      child: projectAsync.view(
        data: (project) => project == null
            ? _Missing(message: l10n.runtimeProjectsMissing)
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _Header(project: project, onNewChat: _newChat),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.l,
                      AppSpacing.s,
                      AppSpacing.l,
                      AppSpacing.s,
                    ),
                    child: _ProjectTabs(
                      value: _tab,
                      onChanged: (tab) => setState(() => _tab = tab),
                    ),
                  ),
                  Expanded(
                    // IndexedStack keeps each tab's scroll position and the
                    // file browser's current folder while switching.
                    child: IndexedStack(
                      index: _tab.index,
                      children: [
                        RuntimeProjectChatsTab(
                          project: project,
                          onNewChat: _newChat,
                        ),
                        WorkspaceBrowserView(
                          active: _tab == RuntimeProjectTab.files,
                          root: projectRoot(project.id),
                          rootLabel: l10n.runtimeProjectsTabFiles,
                          deleteConsequence:
                              l10n.runtimeProjectsFileDeleteConsequence,
                          emptyTitle: l10n.runtimeProjectsFilesEmptyTitle,
                          emptyBody: l10n.runtimeProjectsFilesEmptyBody,
                        ),
                        RuntimeProjectInstructionsTab(project: project),
                        RuntimeProjectSkillsTab(project: project),
                      ],
                    ),
                  ),
                ],
              ),
        loading: () =>
            Center(child: CircularProgressIndicator(color: chroma.accent)),
        event: LogEvents.agentRuntimeProjectsListDegraded,
        style: AsyncErrorStyle.panel,
        onRetry: () => ref.invalidate(projectByIdProvider(widget.projectId)),
      ),
    );
  }
}

class _Header extends ConsumerWidget {
  const _Header({required this.project, required this.onNewChat});

  final Project project;
  final VoidCallback onNewChat;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final chats = ref.watch(projectConversationCountProvider(project.id)).value;
    final files = ref.watch(projectFileCountsProvider).value?[project.id] ?? 0;
    final meta = [
      if (chats != null) l10n.conversationCount(chats),
      l10n.runtimeProjectsFileCount(files),
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        AppSpacing.l,
        AppSpacing.l,
        AppSpacing.s,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              RuntimeProjectTile(
                projectId: project.id,
                icon: project.icon,
                size: 44,
              ),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        project.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.sectionTitle.copyWith(
                          color: chroma.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      meta,
                      style: AppTypography.supporting.copyWith(
                        color: chroma.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.m),
          _NewChatButton(onTap: onNewChat),
        ],
      ),
    );
  }
}

/// The Open Rail New chat action: accent container, accent ink, and a plus
/// that turns a quarter on hover.
class _NewChatButton extends StatelessWidget {
  const _NewChatButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Interactive(
      key: RuntimeProjectDetailScreen.newChatKey,
      style: InteractiveStyle.newChat,
      onTap: onTap,
      semanticLabel: l10n.runtimeProjectsNewChat,
      builder: (context, state, _) => Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          AnimatedRotation(
            duration: AppMotion.accessible(context, AppMotion.med),
            curve: AppMotion.easeSpring,
            turns: state.hovered ? 0.25 : 0,
            child: const Icon(AppIcons.add, size: 18),
          ),
          const SizedBox(width: AppSpacing.s),
          Flexible(
            child: Text(
              l10n.runtimeProjectsNewChat,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.rowTitle,
            ),
          ),
        ],
      ),
    );
  }
}

class _Missing extends StatelessWidget {
  const _Missing({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Text(
          message,
          textAlign: TextAlign.center,
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textSecondary,
            fontSize: 14,
          ),
        ),
      ),
    );
  }
}

/// The project's four parts as a row of pills that scrolls sideways when the
/// labels outgrow the width (long translations, large text).
class _ProjectTabs extends StatelessWidget {
  const _ProjectTabs({required this.value, required this.onChanged});

  final RuntimeProjectTab value;
  final ValueChanged<RuntimeProjectTab> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final tabs = {
      RuntimeProjectTab.chats: (
        AppIcons.chatBubbleOutline,
        l10n.runtimeProjectsTabChats,
      ),
      RuntimeProjectTab.files: (
        AppIcons.folderOutlined,
        l10n.runtimeProjectsTabFiles,
      ),
      RuntimeProjectTab.instructions: (
        AppIcons.fileDocument,
        l10n.runtimeProjectsTabInstructions,
      ),
      RuntimeProjectTab.skills: (
        AppIcons.wandSparkles,
        l10n.runtimeProjectsTabSkills,
      ),
    };
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final MapEntry(key: tab, value: (icon, label))
                in tabs.entries) ...[
              if (tab != RuntimeProjectTab.chats)
                const SizedBox(width: AppSpacing.s),
              PillChip(
                key: ValueKey('runtimeProjects.tab.${tab.name}'),
                icon: icon,
                label: label,
                on: tab == value,
                onTap: () => onChanged(tab),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
