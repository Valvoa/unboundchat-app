// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/widgets/app_surface.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/note.dart';
import '../providers/runtime_project_providers.dart';
import '../screens/runtime_project_instructions_screen.dart';
import 'instructions_size_meter.dart';

/// A project's instructions: what `AGENTS.md` says, how much of the 20,000
/// character budget it uses, and the way into the editor.
class RuntimeProjectInstructionsTab extends ConsumerWidget {
  /// Creates the tab.
  const RuntimeProjectInstructionsTab({super.key, required this.project});

  /// The project.
  final Project project;

  /// Key of the edit action.
  static const editKey = ValueKey('runtimeProjects.instructions.edit');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final document = ref.watch(projectInstructionsProvider(project.id));
    return document.view(
      data: (document) => ListView(
        padding: EdgeInsets.only(
          bottom: AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          SectionHeader(label: l10n.runtimeProjectsInstructionsTitle),
          OpenRailNote(l10n.runtimeProjectsInstructionsIntro),
          AppSurface(
            level: AppSurfaceLevel.panel,
            margin: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            borderRadius: AppRadius.rM,
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      AppIcons.fileDocument,
                      size: 16,
                      color: chroma.accentInk,
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Text(
                      ProjectInstructionsStore.path.name,
                      style: AppTypography.metaMono.copyWith(
                        color: chroma.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.m),
                if (document.exists) ...[
                  Text(
                    document.text.trim(),
                    maxLines: 12,
                    overflow: TextOverflow.fade,
                    style: AppTypography.supporting.copyWith(
                      color: chroma.textPrimary,
                      fontSize: 13,
                      height: 1.5,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.l),
                  InstructionsSizeMeter(characters: document.text.length),
                ] else
                  Text(
                    l10n.runtimeProjectsInstructionsEmpty,
                    style: AppTypography.supporting.copyWith(
                      color: chroma.textTertiary,
                      fontSize: 13,
                      height: 1.5,
                    ),
                  ),
                const SizedBox(height: AppSpacing.l),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: CtaButton(
                    key: editKey,
                    label: document.exists
                        ? l10n.runtimeProjectsInstructionsEdit
                        : l10n.runtimeProjectsInstructionsWrite,
                    icon: AppIcons.editOutlined,
                    variant: document.exists
                        ? CtaVariant.secondary
                        : CtaVariant.primary,
                    onPressed: () => Navigator.of(context).push<void>(
                      platformPageRoute(
                        builder: (_) => RuntimeProjectInstructionsScreen(
                          projectId: project.id,
                          projectName: project.name,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      loading: () =>
          Center(child: CircularProgressIndicator(color: chroma.accent)),
      event: LogEvents.agentRuntimeProjectInstructionsLoadDegraded,
      style: AsyncErrorStyle.panel,
      onRetry: () => ref.invalidate(projectInstructionsProvider(project.id)),
    );
  }
}
