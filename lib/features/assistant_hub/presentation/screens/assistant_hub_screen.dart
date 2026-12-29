// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../agent/domain/agent_memory.dart';
import '../../../agent/presentation/hub/runtime_assistant_hub.dart';

/// Old tab names kept so saved links still open the matching v2 tab.
enum AssistantHubTab { personas, skills, memories }

/// Opens the runtime Assistant hub from existing navigation routes.
class AssistantHubScreen extends StatelessWidget {
  /// Creates the Assistant hub route body.
  const AssistantHubScreen({
    super.key,
    this.initialTab,
    this.initialMemoryFilter = const AgentMemoryFilter(),
  });

  /// Tab requested by a saved or existing route.
  final AssistantHubTab? initialTab;

  /// Selects archived memories for existing provenance links.
  final AgentMemoryFilter initialMemoryFilter;

  @override
  Widget build(BuildContext context) => RuntimeAssistantHubScreen(
    initialMemoryFilter: initialMemoryFilter,
    initialTab: switch (initialTab) {
      AssistantHubTab.skills => RuntimeHubTab.skills,
      AssistantHubTab.memories => RuntimeHubTab.memory,
      AssistantHubTab.personas || null => RuntimeHubTab.identity,
    },
  );
}
