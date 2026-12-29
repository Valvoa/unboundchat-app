// SPDX-License-Identifier: MIT
/// Account preferences travel inside the encrypted model-settings payload.
/// Empty names and false favorites are tombstones so a stale device cannot
/// resurrect a reset. Entries use last-writer-wins; unrelated gateways merge.
class AgentPreferences {
  const AgentPreferences([this.json = const {}]);
  final Map<String, dynamic> json;

  Map<String, dynamic> get entries =>
      Map<String, dynamic>.from(json['entries'] as Map? ?? const {});

  String? name(String id) {
    final value = (entries[id] as Map?)?['name'];
    return value is String && value.isNotEmpty ? value : null;
  }

  Set<String> get favorites => {
    for (final entry in entries.entries)
      if (entry.value is Map && entry.value['favorite'] == true) entry.key,
  };

  AgentPreferences update(String id, {String? name, bool? favorite}) {
    if (json['v'] != null && json['v'] != 1) {
      throw StateError('agent_preferences_version_unsupported');
    }
    final previous = Map<String, dynamic>.from(entries[id] as Map? ?? {});
    final clock = previous['updatedAt'] as int? ?? 0;
    final now = DateTime.now().toUtc().microsecondsSinceEpoch;
    return AgentPreferences({
      ...json,
      'v': 1,
      'entries': {
        ...entries,
        id: {
          ...previous,
          if (name != null) 'name': name.trim(),
          'favorite': ?favorite,
          'updatedAt': now > clock ? now : clock + 1,
        },
      },
    });
  }

  AgentPreferences merge(AgentPreferences incoming) {
    if (incoming.json.isEmpty) return this;
    if (json.isEmpty) return incoming;
    final merged = entries;
    for (final entry in incoming.entries.entries) {
      final local = merged[entry.key] as Map?;
      final remote = entry.value as Map;
      if (local == null ||
          (remote['updatedAt'] as int? ?? 0) >=
              (local['updatedAt'] as int? ?? 0)) {
        merged[entry.key] = remote;
      }
    }
    return AgentPreferences({...json, ...incoming.json, 'entries': merged});
  }
}
