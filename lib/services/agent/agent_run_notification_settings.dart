// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persists whether agent runs may post local notifications.
class AgentRunNotificationSettingsNotifier extends Notifier<bool> {
  static const _enabledKey = 'agent_run_notifications_enabled';
  bool _changedSinceBuild = false;

  @override
  bool build() {
    _load();
    return true;
  }

  Future<void> _load() async {
    final preferences = await SharedPreferences.getInstance();
    if (_changedSinceBuild) return;
    state = preferences.getBool(_enabledKey) ?? true;
  }

  Future<void> setEnabled(bool enabled) async {
    _changedSinceBuild = true;
    state = enabled;
    final preferences = await SharedPreferences.getInstance();
    await preferences.setBool(_enabledKey, enabled);
  }
}

final agentRunNotificationsEnabledProvider =
    NotifierProvider<AgentRunNotificationSettingsNotifier, bool>(
      AgentRunNotificationSettingsNotifier.new,
    );
