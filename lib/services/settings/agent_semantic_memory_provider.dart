// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/local_data/local_data_identity.dart';

/// Persists the future semantic-memory opt-in to SharedPreferences.
///
/// This flag is intentionally inert until an on-device semantic scorer is
/// available. The notifier hydrates lazily on construction, so [state] may be
/// `false` for a tick before the persisted value loads.
class AgentSemanticMemoryEnabledNotifier extends Notifier<bool> {
  static const _key = 'agent_semantic_memory_enabled';
  late LocalDataIdentity _identity;
  Object? _buildToken;

  @override
  bool build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    _identity = identity;
    _buildToken = token;
    ref.onDispose(() {
      if (identical(_buildToken, token)) _buildToken = null;
    });
    _load(identity, token);
    return false;
  }

  Future<void> _load(LocalDataIdentity identity, Object token) async {
    final prefs = await ref.read(localDataPreferencesProvider(identity));
    final loaded = prefs.getBool(_key) ?? false;
    if (_identity != identity || !identical(_buildToken, token)) return;
    state = loaded;
  }

  Future<void> setEnabled(bool enabled) async {
    final identity = _identity;
    state = enabled;
    final prefs = await ref.read(localDataPreferencesProvider(identity));
    await prefs.setBool(_key, enabled);
  }
}

final agentSemanticMemoryEnabledProvider =
    NotifierProvider<AgentSemanticMemoryEnabledNotifier, bool>(
      AgentSemanticMemoryEnabledNotifier.new,
    );
