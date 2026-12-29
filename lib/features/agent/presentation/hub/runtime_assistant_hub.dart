// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../data/providers/agent_engagement_provider.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../shared/widgets/app_surface.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../domain/agent_memory.dart';
import 'runtime_hub_identity_tab.dart';
import 'runtime_hub_keys.dart';
import 'runtime_hub_memory_tab.dart';
import 'runtime_hub_skills_tab.dart';
import 'runtime_hub_tab_bar.dart';

/// The three tabs of the runtime v2 Assistant hub (refinement §2).
enum RuntimeHubTab {
  /// Agent identity (SOUL) and personalities.
  identity,

  /// The skills library.
  skills,

  /// MEMORY, USER, pending changes and the archive.
  memory,
}

/// The Assistant hub with agent runtime v2 on: where the user sees and shapes
/// what the agent is and what it learned.
class RuntimeAssistantHubScreen extends ConsumerStatefulWidget {
  /// Creates the hub, opened on [initialTab].
  const RuntimeAssistantHubScreen({
    super.key,
    this.initialTab = RuntimeHubTab.identity,
    this.initialMemoryFilter = const AgentMemoryFilter(),
  });

  /// The tab shown first.
  final RuntimeHubTab initialTab;

  /// Archive selection carried by a provenance link.
  final AgentMemoryFilter initialMemoryFilter;

  @override
  ConsumerState<RuntimeAssistantHubScreen> createState() =>
      _RuntimeAssistantHubScreenState();
}

class _RuntimeAssistantHubScreenState
    extends ConsumerState<RuntimeAssistantHubScreen> {
  late RuntimeHubTab _tab = widget.initialTab;

  @override
  void initState() {
    super.initState();
    _recordTab(_tab);
  }

  void _recordTab(RuntimeHubTab tab) {
    final feature = switch (tab) {
      RuntimeHubTab.memory => 'assistant_memory_opened',
      RuntimeHubTab.skills => 'assistant_skills_opened',
      RuntimeHubTab.identity => null,
    };
    if (feature != null) ref.read(agentEngagementProvider)(feature);
  }

  void _selectTab(RuntimeHubTab tab) {
    _recordTab(tab);
    setState(() => _tab = tab);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsScaffold(
      key: const ValueKey(RuntimeHubKeys.screen),
      title: l10n.assistantHub,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            key: const ValueKey(RuntimeHubKeys.tabs),
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.m,
              AppSpacing.l,
              AppSpacing.m,
            ),
            child: RuntimeHubTabBar<RuntimeHubTab>(
              items: [
                RuntimeHubTabItem(
                  value: RuntimeHubTab.identity,
                  label: l10n.runtimeHubTabIdentity,
                  icon: AppIcons.fingerprint,
                ),
                RuntimeHubTabItem(
                  value: RuntimeHubTab.skills,
                  label: l10n.runtimeHubTabSkills,
                  icon: AppIcons.wandSparkles,
                ),
                RuntimeHubTabItem(
                  value: RuntimeHubTab.memory,
                  label: l10n.runtimeHubTabMemory,
                  icon: AppIcons.brain,
                ),
              ],
              value: _tab,
              onChanged: _selectTab,
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.l,
                0,
                AppSpacing.l,
                AppSpacing.l,
              ),
              child: AppSurface(
                key: const ValueKey(RuntimeHubKeys.panel),
                level: AppSurfaceLevel.panel,
                borderRadius: AppRadius.rL,
                clipBehavior: Clip.antiAlias,
                // IndexedStack keeps each tab's scroll position and search
                // while the user moves between them.
                child: IndexedStack(
                  index: _tab.index,
                  children: [
                    RuntimeHubIdentityTab(
                      onOpenSkills: () => _selectTab(RuntimeHubTab.skills),
                    ),
                    const RuntimeHubSkillsTab(),
                    RuntimeHubMemoryTab(
                      initialMemoryFilter: widget.initialMemoryFilter,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
