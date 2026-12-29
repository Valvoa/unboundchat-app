// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/widgets/open_rail/kit/radio_card.dart';
import '../../../../agent/domain/agent_chat_settings.dart';
import '../../../../chat/presentation/desktop/workspace_expand_strip.dart';
import '../../../../../core/config/page_transitions.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../models/presentation/screens/model_selection_screen.dart';
import '../../../../projects/presentation/providers/project_providers.dart';
import '../../../../projects/presentation/screens/projects_screen.dart';
import '../../../../agent/data/providers/agent_chat_settings_provider.dart';
import '../../../../agent/presentation/settings/runtime_agent_settings_screen.dart';
import '../../../../agent/presentation/widgets/agent_autonomy_selector.dart';
import '../../../../ssh/presentation/ssh_targets_screen.dart';
import '../../providers/system_prompt_provider.dart';
import '../settings_card.dart';
import '../settings_row.dart';
import '../../../../../core/navigation/app_routes.dart';

/// Mobile-shell wrapper for the "Chat" section: helper-model picker,
/// system prompts, folders (premium), model defaults, web search
/// settings (premium).
class ChatSection extends ConsumerWidget {
  const ChatSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.chat),
        SettingsCard(children: chatSectionTiles()),
      ],
    );
  }
}

/// Tile list for the Chat section. Shared by [ChatSection] (mobile) and
/// `DesktopSettingsShell`'s per-category page.
///
List<Widget> chatSectionTiles() {
  return [
    const _AssistantHubTile(),
    const _AgenticChatsTile(),
    const _VisualsTile(),
    const _SshTargetsTile(),
    const _ProjectsTile(),
    const _ModelDefaultsTile(),
  ];
}

class _SshTargetsTile extends StatelessWidget {
  const _SshTargetsTile();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.terminal,
      title: l10n.sshTargets,
      subtitle: l10n.sshTargetsSubtitle,
      onTap: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const SshTargetsScreen()),
      ),
    );
  }
}

class _AssistantHubTile extends ConsumerWidget {
  const _AssistantHubTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final defaultPromptAsync = ref.watch(defaultSystemPromptProvider);
    final promptName = defaultPromptAsync.whenOrNull(
      data: (prompt) => prompt?.name,
    );
    // One hub row replaces the former System Prompts / Agent recipes /
    // (Data-section) Memories trio (P114). Subtitle keeps surfacing the
    // active persona.
    return SettingsRow(
      icon: AppIcons.psychologyOutlined,
      title: l10n.assistantHub,
      subtitle: promptName ?? l10n.none,
      onTap: () => context.pushRoute(const AssistantHubRoute()),
    );
  }
}

class _AgenticChatsTile extends ConsumerWidget {
  const _AgenticChatsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final settings = ref.watch(agentChatSettingsProvider);
    // The screen waits for stored values itself, so the row stays tappable.
    return SettingsRow(
      icon: AppIcons.autoAwesome,
      title: l10n.agentModeBadge,
      subtitle: l10n.runtimeSettingsAgentSubtitle,
      rightText: agentAutonomyLabel(l10n, settings.autonomy),
      onTap: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const RuntimeAgentSettingsScreen()),
      ),
    );
  }
}

class _ProjectsTile extends ConsumerWidget {
  const _ProjectsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final projectsAsync = ref.watch(projectsProvider);
    final projectCount = projectsAsync.whenOrNull(data: (p) => p.length) ?? 0;
    return SettingsRow(
      icon: AppIcons.folderOpenOutlined,
      title: l10n.projects,
      subtitle: l10n.projectCount(projectCount),
      onTap: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const ProjectsScreen()),
      ),
    );
  }
}

class _ModelDefaultsTile extends StatelessWidget {
  const _ModelDefaultsTile();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.tune,
      title: l10n.modelDefaults,
      subtitle: l10n.modelDefaultsSubtitle,
      onTap: () => Navigator.push(
        context,
        platformPageRoute(
          builder: (_) => const ModelSelectionScreen(),
          settings: const RouteSettings(name: WorkspaceExpandStrip.optOutName),
        ),
      ),
    );
  }
}

class _VisualsTile extends ConsumerWidget {
  const _VisualsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final settings = ref.watch(agentChatSettingsProvider);
    final level = settings.visualsLevel;
    final ready = ref.watch(isAgentChatSettingsResolvedProvider);
    final labels = {
      VisualsLevel.off: l10n.off,
      VisualsLevel.less: l10n.settingsVisualsLess,
      VisualsLevel.normal: l10n.settingsVisualsNormal,
    };
    return SettingsRow(
      icon: AppIcons.barChart,
      title: l10n.settingsVisualsTitle,
      subtitle: l10n.settingsVisualsSubtitle,
      rightText: labels[level],
      semanticLabel: '${l10n.settingsVisualsTitle}: ${labels[level]}',
      enabled: ready,
      onTap: () {
        // Capture the current notifier so a sheet cannot mutate a new account.
        final notifier = ref.read(agentChatSettingsProvider.notifier);
        showAppSheet<void>(
          context: context,
          builder: (sheetContext) => SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(AppSpacing.l),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SectionHeader(label: l10n.settingsVisualsTitle),
                  for (final option in VisualsLevel.values) ...[
                    RadioCard<VisualsLevel>(
                      value: option,
                      groupValue: level,
                      title: labels[option]!,
                      onChanged: (value) {
                        if (!context.mounted ||
                            !identical(
                              settings,
                              ref.read(agentChatSettingsProvider),
                            )) {
                          Navigator.pop(sheetContext);
                          return;
                        }
                        notifier.updateVisualsLevel(value);
                        Navigator.pop(sheetContext);
                      },
                    ),
                    const SizedBox(height: AppSpacing.s),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
