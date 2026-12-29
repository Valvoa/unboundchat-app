// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/open_rail/kit/empty_state.dart';
import '../../../../shared/widgets/open_rail/kit/note.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../../workspace/presentation/providers/workspace_browser_providers.dart';
import '../../../workspace/presentation/screens/workspace_file_viewer_screen.dart';
import '../providers/runtime_project_providers.dart';

/// A project's skills (`/project/.skills`), read-only, with a way to the
/// Skills library. The agent uses them in this project's chats.
class RuntimeProjectSkillsTab extends ConsumerWidget {
  /// Creates the tab.
  const RuntimeProjectSkillsTab({super.key, required this.project});

  /// The project.
  final Project project;

  /// Key of the Skills library link.
  static const libraryKey = ValueKey('runtimeProjects.skills.library');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final skills = ref.watch(projectSkillsProvider(project.id));
    return skills.view(
      data: (skills) => ListView(
        padding: EdgeInsets.only(
          top: AppSpacing.s,
          bottom: AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          OpenRailNote(l10n.runtimeProjectsSkillsIntro),
          if (skills.isEmpty)
            OpenRailEmptyState(
              title: l10n.runtimeProjectsSkillsEmptyTitle,
              message: l10n.runtimeProjectsSkillsEmptyBody,
              logo: 48,
            )
          else
            SettingsCard(
              children: [
                for (final skill in skills)
                  _SkillRow(
                    skill: skill,
                    onOpen: () => openWorkspaceFile(
                      context,
                      WorkspaceLocation.project(project.id, skill.path),
                      mimeType: 'text/markdown',
                    ),
                  ),
              ],
            ),
          const SizedBox(height: AppSpacing.m),
          SettingsCard(
            children: [
              SettingsRow(
                key: libraryKey,
                icon: AppIcons.library,
                title: l10n.runtimeProjectsSkillsLibrary,
                subtitle: l10n.runtimeProjectsSkillsLibrarySubtitle,
                onTap: () => context.pushRoute<void>(
                  const AssistantHubRoute(tab: 'skills'),
                ),
              ),
            ],
          ),
        ],
      ),
      loading: () =>
          Center(child: CircularProgressIndicator(color: chroma.accent)),
      event: LogEvents.agentRuntimeProjectSkillsLoadDegraded,
      style: AsyncErrorStyle.panel,
      onRetry: () => ref.invalidate(projectSkillsProvider(project.id)),
    );
  }
}

class _SkillRow extends StatelessWidget {
  const _SkillRow({required this.skill, required this.onOpen});

  final ProjectSkillSummary skill;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final description = skill.description.isEmpty
        ? l10n.runtimeProjectsSkillUnreadable
        : skill.description;
    return Interactive(
      style: InteractiveStyle.settingsRow,
      onTap: onOpen,
      semanticLabel: '${skill.name}, $description',
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 32,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: chroma.surfaceRaised,
              borderRadius: BorderRadius.circular(AppRadius.tile),
              border: Border.all(color: chroma.borderSubtle),
            ),
            child: Icon(
              AppIcons.wandSparkles,
              size: 16,
              color: chroma.accentInk,
            ),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  skill.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.keyMono.copyWith(
                    color: chroma.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  description,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: skill.description.isEmpty
                        ? chroma.warning
                        : chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.s),
            child: Icon(
              AppIcons.chevronRight,
              size: 14,
              color: chroma.textDisabled,
            ),
          ),
        ],
      ),
    );
  }
}
