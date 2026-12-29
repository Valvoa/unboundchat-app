// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/data/providers/model_settings_provider.dart';

/// Both gateway modes use account settings, never mutable relay metadata.
/// This is deliberately independent of setup/store policy on Apple platforms.
final agentDisplayNamesProvider = Provider<Map<String, String>>((ref) {
  ref.watch(modelSettingsProvider);
  final prefs = ref.read(modelSettingsProvider.notifier).agentPreferences;
  return {for (final id in prefs.entries.keys) id: ?prefs.name(id)};
});
