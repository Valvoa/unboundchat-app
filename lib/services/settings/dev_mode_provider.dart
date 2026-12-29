// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persists the user's dev-mode toggle to SharedPreferences.
///
/// Dev mode gates internal-only UI (extra debug panels, the agent-test
/// indicator, raw log views) so curious users have to explicitly opt
/// in. The notifier hydrates lazily on construction — `state` may be
/// `false` for a tick before the persisted value loads.
class DevModeNotifier extends Notifier<bool> {
  static const _key = 'dev_mode_enabled';

  @override
  bool build() {
    _load();
    return false;
  }

  Future<void> _load() async {
    state = await persistedEnabled();
  }

  /// Reads the durable flag for cold-start route guards.
  static Future<bool> persistedEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_key) ?? false;
  }

  Future<void> setEnabled(bool enabled) async {
    state = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_key, enabled);
  }
}

final devModeProvider = NotifierProvider<DevModeNotifier, bool>(
  DevModeNotifier.new,
);
