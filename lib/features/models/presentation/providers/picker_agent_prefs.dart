// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/providers/model_settings_provider.dart';

export '../../data/providers/recent_agents_provider.dart'
    show pickerRecentAgentsProvider;

/// Stable gateway IDs, shared by relay and encrypted conversation engines.
final pickerFavoriteAgentsProvider =
    NotifierProvider<PickerFavoriteAgents, Set<String>>(
      PickerFavoriteAgents.new,
    );

class PickerFavoriteAgents extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    ref.watch(modelSettingsProvider);
    return ref.read(modelSettingsProvider.notifier).agentPreferences.favorites;
  }

  Future<void> toggle(String gatewayId) => ref
      .read(modelSettingsProvider.notifier)
      .updateAgentPreferences(gatewayId, toggleFavorite: true);
}
