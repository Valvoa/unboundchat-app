// SPDX-License-Identifier: MIT
import 'agent_permission.dart';

/// Run metadata containing the private sources already read by the run.
const agentPrivateContextMetadataKey = 'agentPrivateContext';

/// Private input kinds, independent of permission decisions.
enum AgentPrivateContextSource {
  /// Prior conversation messages.
  history('history'),

  /// Saved memories or digests.
  memory('memory'),

  /// Attached project files.
  projectVault('projectVault'),

  /// Contents read from the run workspace.
  workspaceContent('workspaceContent'),

  /// Private connector content.
  connectorContent('connectorContent'),

  /// Text extracted from an image.
  ocr('ocr'),

  /// Private context returned by a delegated child.
  childRun('childRun'),

  /// Private context inherited from a previous run.
  continuation('continuation');

  /// Binds a source to its stable storage token.
  const AgentPrivateContextSource(this.jsonName);

  /// Stable name in persisted metadata.
  final String jsonName;
}

/// Parses a stable source token, accepting the enum name as well.
AgentPrivateContextSource? agentPrivateContextSourceFromJson(String? value) {
  for (final source in AgentPrivateContextSource.values) {
    if (source.jsonName == value || source.name == value) return source;
  }
  return null;
}

/// Returns every private-read source declared by the permission categories.
Set<AgentPrivateContextSource> agentPrivateContextSourcesForPermissions(
  Iterable<AgentPermissionCategory> categories,
) => {for (final category in categories) ?_sourceForPermission(category)};

AgentPrivateContextSource? _sourceForPermission(
  AgentPermissionCategory category,
) => switch (category) {
  AgentPermissionCategory.memoryRead => AgentPrivateContextSource.memory,
  AgentPermissionCategory.historyRead => AgentPrivateContextSource.history,
  AgentPermissionCategory.projectVaultRead =>
    AgentPrivateContextSource.projectVault,
  AgentPermissionCategory.workspaceContentRead =>
    AgentPrivateContextSource.workspaceContent,
  AgentPermissionCategory.connectorContentRead =>
    AgentPrivateContextSource.connectorContent,
  AgentPermissionCategory.ocrImageExtraction => AgentPrivateContextSource.ocr,
  _ => null,
};

/// Immutable, monotonic record of private inputs used by one run.
class AgentPrivateContextState {
  const AgentPrivateContextState._(this.sources, this.since);

  /// An untainted run has no metadata key and no first-taint step.
  static const empty = AgentPrivateContextState._({}, null);

  /// Private sources seen so far; callers cannot mutate this set.
  final Set<AgentPrivateContextSource> sources;

  /// Step at which this run first became tainted, or null for a clean run.
  final int? since;

  /// Whether any private source has been read.
  bool get isTainted => sources.isNotEmpty;

  /// Reads metadata conservatively, including failure to decode the outer JSON.
  factory AgentPrivateContextState.fromRunMetadata(
    Map<String, dynamic>? metadata, {
    bool isMalformed = false,
  }) {
    if (isMalformed) return AgentPrivateContextState.failClosed();
    if (!(metadata?.containsKey(agentPrivateContextMetadataKey) ?? false)) {
      return empty;
    }
    final raw = metadata![agentPrivateContextMetadataKey];
    if (raw is! Map ||
        raw.keys.any(
          (key) => !const {'version', 'sources', 'since'}.contains(key),
        ) ||
        raw['version'] is! int ||
        raw['version'] != 1 ||
        raw['sources'] is! List ||
        raw['since'] is! int ||
        (raw['since'] as int) < 0) {
      return AgentPrivateContextState.failClosed();
    }
    final sources = <AgentPrivateContextSource>{};
    for (final member in raw['sources'] as List) {
      final source = member is String
          ? agentPrivateContextSourceFromJson(member)
          : null;
      if (source == null) return AgentPrivateContextState.failClosed();
      sources.add(source);
    }
    if (sources.isEmpty) return empty;
    return AgentPrivateContextState._(
      Set.unmodifiable(sources),
      raw['since'] as int,
    );
  }

  /// Treats unknown or corrupt state as every private source, from step zero.
  factory AgentPrivateContextState.failClosed() => AgentPrivateContextState._(
    Set.unmodifiable(AgentPrivateContextSource.values),
    0,
  );

  /// Adds sources without changing a first-taint step already recorded.
  AgentPrivateContextState merge(
    Set<AgentPrivateContextSource> added, {
    required int sinceStepIndex,
  }) {
    if (sinceStepIndex < 0) {
      throw ArgumentError.value(sinceStepIndex, 'sinceStepIndex');
    }
    if (added.isEmpty) return this;
    return AgentPrivateContextState._(
      Set.unmodifiable({...sources, ...added}),
      since ?? sinceStepIndex,
    );
  }

  /// Produces stable sorted tokens; clean states should be omitted from metadata.
  Map<String, dynamic> toJson() => {
    'version': 1,
    'sources': sources.map((source) => source.jsonName).toList()..sort(),
    'since': since ?? 0,
  };
}
