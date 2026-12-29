// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/circular_icon_button.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/empty_state.dart';
import '../../../../shared/widgets/open_rail/kit/note.dart';
import '../../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../../chat/presentation/providers/conversation_list_ports.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../../workspace/presentation/screens/home_browser_screen.dart';
import '../providers/project_providers.dart';
import '../providers/runtime_project_providers.dart';
import '../widgets/runtime_project_dialogs.dart';
import '../widgets/runtime_project_tile.dart';
import 'runtime_project_detail_screen.dart';

/// Opens a project's own screen, optionally on [tab].
Future<void> openRuntimeProject(
  BuildContext context,
  int projectId, {
  RuntimeProjectTab tab = RuntimeProjectTab.chats,
}) {
  return Navigator.of(context).push<void>(
    platformPageRoute(
      builder: (_) =>
          RuntimeProjectDetailScreen(projectId: projectId, initialTab: tab),
    ),
  );
}

/// Projects are persistent folders that hold
/// files, instructions (`AGENTS.md`), project skills and chats. Folders the
/// upgrade turned into projects are listed with the rest.
class RuntimeProjectsScreen extends ConsumerWidget {
  /// Creates the screen.
  const RuntimeProjectsScreen({super.key});

  /// Key of the header "New project" action.
  static const newProjectKey = ValueKey('runtimeProjects.new');

  /// Key of the Home row.
  static const homeKey = ValueKey('runtimeProjects.home');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final projectsAsync = ref.watch(projectsProvider);
    return SettingsScaffold(
      title: l10n.projects,
      actions: [
        CircularIconButton(
          key: newProjectKey,
          icon: AppIcons.add,
          tooltip: l10n.createProject,
          onPressed: () => _create(context, ref),
        ),
        const SizedBox(width: AppSpacing.xs),
      ],
      child: projectsAsync.view(
        data: (projects) => _body(context, ref, projects),
        loading: () =>
            Center(child: CircularProgressIndicator(color: chroma.accent)),
        event: LogEvents.agentRuntimeProjectsListDegraded,
        style: AsyncErrorStyle.panel,
        onRetry: () => ref.invalidate(projectsProvider),
      ),
    );
  }

  Future<void> _create(BuildContext context, WidgetRef ref) async {
    final project = await createRuntimeProject(context, ref);
    if (project != null && context.mounted) {
      await openRuntimeProject(context, project.id);
    }
  }

  Widget _body(BuildContext context, WidgetRef ref, List<Project> projects) {
    final l10n = AppLocalizations.of(context)!;
    final sorted = [...projects]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return ListView(
      padding: EdgeInsets.only(
        top: AppSpacing.m,
        bottom: AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
      ),
      children: [
        OpenRailNote(l10n.runtimeProjectsIntro),
        _FolderMergeNotice(projects: projects),
        SectionHeader(label: l10n.runtimeProjectsEverywhere),
        SettingsCard(
          children: [
            SettingsRow(
              key: homeKey,
              icon: PhosphorIconsRegular.house,
              title: l10n.runtimeHomeTitle,
              subtitle: l10n.runtimeProjectsHomeSubtitle,
              onTap: () => openHomeBrowser(context),
            ),
          ],
        ),
        SectionHeader(label: '${l10n.projects} · ${sorted.length}'),
        if (sorted.isEmpty)
          OpenRailEmptyState(
            title: l10n.noProjects,
            message: l10n.runtimeProjectsEmptyBody,
            logo: 48,
            action: CtaButton(
              label: l10n.createProject,
              icon: AppIcons.add,
              onPressed: () => _create(context, ref),
            ),
          )
        else
          SettingsCard(
            children: [
              for (final project in sorted)
                RuntimeProjectRow(
                  key: ValueKey('runtimeProjects.row.${project.id}'),
                  project: project,
                ),
            ],
          ),
      ],
    );
  }
}

/// One project in the list: tile, name, chat and file counts, and a menu.
class RuntimeProjectRow extends ConsumerWidget {
  /// Creates a row.
  const RuntimeProjectRow({super.key, required this.project});

  /// The project.
  final Project project;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final chats = ref.watch(projectConversationCountProvider(project.id)).value;
    final files = ref.watch(projectFileCountsProvider).value?[project.id] ?? 0;
    final meta = chats == null
        ? l10n.runtimeProjectsFileCount(files)
        : '${l10n.conversationCount(chats)} · '
              '${l10n.runtimeProjectsFileCount(files)}';
    return Interactive(
      style: InteractiveStyle.settingsRow,
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        AppSpacing.m,
        AppSpacing.xs,
        AppSpacing.m,
      ),
      onTap: () => openRuntimeProject(context, project.id),
      semanticLabel: '${project.name}, $meta',
      child: Row(
        children: [
          RuntimeProjectTile(projectId: project.id, icon: project.icon),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  project.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.rowTitle.copyWith(
                    color: chroma.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  meta,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ),
          RuntimeProjectMenuButton(
            project: project,
            chatCount: chats ?? 0,
            fileCount: files,
          ),
        ],
      ),
    );
  }
}

/// The one-time Folders → Projects notice (contract Q11): chats that were in
/// a folder and also attached to a different project now show only in that
/// project.
class _FolderMergeNotice extends ConsumerWidget {
  const _FolderMergeNotice({required this.projects});

  final List<Project> projects;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final dismissed = ref.watch(folderMergeNoticeDismissedProvider).value;
    if (dismissed != false) return const SizedBox.shrink();
    final conversations = ref.watch(conversationsProvider).value ?? const [];
    final visibleIds = {
      for (final item
          in ref.watch(visibleConversationListViewProvider).value ?? const [])
        item.localConversationId,
    };
    final affected = foldersNotFollowed(
      conversations.where((c) => visibleIds.contains(c.id)).toList(),
      projects,
    ).length;
    if (affected == 0) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StateCard(
          icon: AppIcons.infoOutline,
          tone: StateCardTone.warn,
          title: l10n.runtimeProjectsFolderNoticeTitle,
          subtitle: l10n.runtimeProjectsFolderNoticeBody(affected),
          margin: const EdgeInsetsDirectional.fromSTEB(
            AppSpacing.l,
            AppSpacing.m,
            AppSpacing.l,
            0,
          ),
        ),
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            AppSpacing.l,
            AppSpacing.xs,
            AppSpacing.l,
            0,
          ),
          child: Align(
            alignment: AlignmentDirectional.centerEnd,
            child: IntrinsicWidth(
              child: AppDialogButton(
                key: const ValueKey('runtimeProjects.folderNotice.dismiss'),
                label: l10n.runtimeProjectsFolderNoticeDismiss,
                variant: AppDialogButtonVariant.ghost,
                onPressed: () => ref
                    .read(folderMergeNoticeDismissedProvider.notifier)
                    .dismiss(),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
