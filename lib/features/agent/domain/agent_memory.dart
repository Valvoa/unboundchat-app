// SPDX-License-Identifier: MIT
import '../../../core/database/tables.dart';

class AgentMemoryLimits {
  const AgentMemoryLimits._();

  static const maxUuidChars = 64;
  static const maxTitleChars = 160;
  static const maxSummaryChars = 2000;
  static const maxDetailsJsonBytes = 16 * 1024;
  static const maxProvenanceJsonBytes = 4 * 1024;
  static const maxSourceLabelChars = 120;
  static const maxConfidenceReasonChars = 240;
  static const maxActorChars = 32;
  static const defaultListLimit = 100;
  static const maxListLimit = 200;
  static const defaultHydrationLimit = 20;
  static const maxHydrationLimit = 50;
}

const agentMemoryHydrationMetadataKey = 'agentMemoryHydration';
const agentMemoryHydrationRelevanceVersion = 1;
const agentMemoryWritesMetadataKey = 'agentMemoryWrites';
const agentMemoryRememberCapabilityName = 'agent_memory_remember';

/// Reserved uuid of the singleton bounded user-profile memory. Kept
/// underscore-free because repository identifiers restrict the charset.
const agentUserProfileMemoryUuid = 'agent.profile.global';

/// Hard bound for the user-profile summary; smaller than
/// [AgentMemoryLimits.maxSummaryChars] so edits never hit the column limit.
const agentUserProfileMaxChars = 1800;

const agentUserProfileRefreshMetadataKey = 'agentUserProfileRefresh';
const agentUserProfileRefreshVersion = 1;

/// Reserved uuid of the singleton global user-memory digest. It is eligible
/// for hydration only when the resolved scope includes global memory. Kept
/// underscore-free because repository identifiers restrict the charset. Reuses
/// [AgentMemoryType.profile] so the row is device-local (absent from
/// [agentMemorySyncableTypes]) and pinned rather than ranked during hydration.
const agentUserDigestMemoryUuid = 'agent.digest.global';

/// Hard bound for the digest summary; smaller than
/// [AgentMemoryLimits.maxSummaryChars] so edits never hit the column limit.
const agentUserDigestMaxChars = 1800;

/// 80%-capacity consolidation signal: once the stored digest reaches this
/// length the caller should ask the model to merge/trim before adding more.
const agentUserDigestConsolidateThresholdChars =
    (agentUserDigestMaxChars * 4) ~/ 5;

const agentUserDigestRefreshMetadataKey = 'agentUserDigestRefresh';
const agentUserDigestRefreshVersion = 1;

/// Counts-only status of the post-run learned-skill drafting step. Persisted in
/// run metadata; like the profile/digest refresh keys it never carries skill
/// text — only a version, a status token, and a char count.
const agentLearnedSkillDraftMetadataKey = 'agentLearnedSkillDraft';
const agentLearnedSkillDraftVersion = 1;

/// Counts-only audit record of agent-proposed memory writes for a run.
/// Persisted in run metadata under [agentMemoryWritesMetadataKey]; must
/// never carry memory text.
class AgentMemoryWriteStats {
  const AgentMemoryWriteStats({
    this.proposed = 0,
    this.written = 0,
    this.merged = 0,
    this.superseded = 0,
    this.rejected = 0,
  });

  static const version = 1;

  final int proposed;
  final int written;
  final int merged;
  final int superseded;
  final int rejected;

  factory AgentMemoryWriteStats.fromMetadata(Map<String, dynamic> metadata) {
    final raw = metadata[agentMemoryWritesMetadataKey];
    if (raw is! Map) return const AgentMemoryWriteStats();
    int count(String key) {
      final value = raw[key];
      if (value is int && value >= 0) return value;
      return 0;
    }

    return AgentMemoryWriteStats(
      proposed: count('proposed'),
      written: count('written'),
      merged: count('merged'),
      superseded: count('superseded'),
      rejected: count('rejected'),
    );
  }

  AgentMemoryWriteStats increment({
    bool proposed = false,
    bool written = false,
    bool merged = false,
    bool superseded = false,
    bool rejected = false,
  }) {
    return AgentMemoryWriteStats(
      proposed: this.proposed + (proposed ? 1 : 0),
      written: this.written + (written ? 1 : 0),
      merged: this.merged + (merged ? 1 : 0),
      superseded: this.superseded + (superseded ? 1 : 0),
      rejected: this.rejected + (rejected ? 1 : 0),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'version': version,
      'proposed': proposed,
      'written': written,
      'merged': merged,
      'superseded': superseded,
      'rejected': rejected,
    };
  }
}

enum AgentMemoryExportFormat { json, markdown }

/// Memory types that participate in multi-device sync.
///
/// EXCLUDES `profile` (the per-device auto-generated user-profile singleton —
/// syncing it would clobber each device's profile across the account) and
/// `continuationState` (ephemeral per-run resume state). Both stay
/// device-local. This is the single predicate gating what gets enqueued for
/// sync (repository write-paths + initial-sync sweep); change this set to
/// adjust the policy in one place.
const Set<AgentMemoryType> agentMemorySyncableTypes = {
  AgentMemoryType.memory,
  AgentMemoryType.user,
  AgentMemoryType.record,
  AgentMemoryType.task,
  AgentMemoryType.decision,
  AgentMemoryType.preference,
};

/// Whether an [AgentMemoryType] participates in multi-device sync.
bool isSyncableAgentMemoryType(AgentMemoryType type) =>
    agentMemorySyncableTypes.contains(type);

class AgentMemoryFilter {
  const AgentMemoryFilter({
    this.scopes,
    this.types,
    this.statuses,
    this.projectId,
    this.conversationId,
    this.includeDeleted = false,
    this.includeInHydration,
    this.sourceKind,
    this.sourceLabel,
    this.sourceAgentRunId,
    this.sourceProjectFileId,
    this.sourceWorkspaceFileId,
  });

  final Set<AgentMemoryScope>? scopes;
  final Set<AgentMemoryType>? types;
  final Set<AgentMemoryStatus>? statuses;
  final int? projectId;
  final int? conversationId;
  final bool includeDeleted;
  final bool? includeInHydration;
  final AgentMemorySourceKind? sourceKind;

  /// Exact-match filter on the memory's `sourceLabel` column. Chat-tier
  /// `record`/`task` capabilities store their category in `sourceLabel`, so
  /// this lets a category filter map onto the shared query builder.
  final String? sourceLabel;
  final int? sourceAgentRunId;
  final int? sourceProjectFileId;
  final int? sourceWorkspaceFileId;

  AgentMemoryFilter copyWith({
    Set<AgentMemoryScope>? scopes,
    Set<AgentMemoryType>? types,
    Set<AgentMemoryStatus>? statuses,
    int? projectId,
    bool clearProjectId = false,
    int? conversationId,
    bool clearConversationId = false,
    bool? includeDeleted,
    bool? includeInHydration,
    bool clearIncludeInHydration = false,
    AgentMemorySourceKind? sourceKind,
    bool clearSourceKind = false,
    String? sourceLabel,
    bool clearSourceLabel = false,
    int? sourceAgentRunId,
    bool clearSourceAgentRunId = false,
    int? sourceProjectFileId,
    bool clearSourceProjectFileId = false,
    int? sourceWorkspaceFileId,
    bool clearSourceWorkspaceFileId = false,
  }) {
    return AgentMemoryFilter(
      scopes: scopes ?? this.scopes,
      types: types ?? this.types,
      statuses: statuses ?? this.statuses,
      projectId: clearProjectId ? null : projectId ?? this.projectId,
      conversationId: clearConversationId
          ? null
          : conversationId ?? this.conversationId,
      includeDeleted: includeDeleted ?? this.includeDeleted,
      includeInHydration: clearIncludeInHydration
          ? null
          : includeInHydration ?? this.includeInHydration,
      sourceKind: clearSourceKind ? null : sourceKind ?? this.sourceKind,
      sourceLabel: clearSourceLabel ? null : sourceLabel ?? this.sourceLabel,
      sourceAgentRunId: clearSourceAgentRunId
          ? null
          : sourceAgentRunId ?? this.sourceAgentRunId,
      sourceProjectFileId: clearSourceProjectFileId
          ? null
          : sourceProjectFileId ?? this.sourceProjectFileId,
      sourceWorkspaceFileId: clearSourceWorkspaceFileId
          ? null
          : sourceWorkspaceFileId ?? this.sourceWorkspaceFileId,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is AgentMemoryFilter &&
        _setEquals(scopes, other.scopes) &&
        _setEquals(types, other.types) &&
        _setEquals(statuses, other.statuses) &&
        projectId == other.projectId &&
        conversationId == other.conversationId &&
        includeDeleted == other.includeDeleted &&
        includeInHydration == other.includeInHydration &&
        sourceKind == other.sourceKind &&
        sourceLabel == other.sourceLabel &&
        sourceAgentRunId == other.sourceAgentRunId &&
        sourceProjectFileId == other.sourceProjectFileId &&
        sourceWorkspaceFileId == other.sourceWorkspaceFileId;
  }

  @override
  int get hashCode => Object.hash(
    _setHash(scopes),
    _setHash(types),
    _setHash(statuses),
    projectId,
    conversationId,
    includeDeleted,
    includeInHydration,
    sourceKind,
    sourceLabel,
    sourceAgentRunId,
    sourceProjectFileId,
    sourceWorkspaceFileId,
  );
}

class AgentMemoryDraft {
  const AgentMemoryDraft({
    this.memoryUuid,
    required this.type,
    required this.title,
    required this.summary,
    this.details,
    required this.scope,
    this.projectId,
    this.conversationId,
    this.sourceKind = AgentMemorySourceKind.user,
    this.sourceLabel,
    this.sourceAgentRunId,
    this.sourceProjectFileId,
    this.sourceWorkspaceFileId,
    this.provenance,
    this.confidence = 1.0,
    this.confidenceReason,
    this.includeInHydration = true,
    this.status = AgentMemoryStatus.active,
  });

  final String? memoryUuid;
  final AgentMemoryType type;
  final String title;
  final String summary;
  final Map<String, dynamic>? details;
  final AgentMemoryScope scope;
  final int? projectId;
  final int? conversationId;
  final AgentMemorySourceKind sourceKind;
  final String? sourceLabel;
  final int? sourceAgentRunId;
  final int? sourceProjectFileId;
  final int? sourceWorkspaceFileId;
  final Map<String, dynamic>? provenance;
  final double confidence;
  final String? confidenceReason;
  final bool includeInHydration;
  final AgentMemoryStatus status;
}

class AgentMemoryPatch {
  const AgentMemoryPatch({
    this.type,
    this.title,
    this.summary,
    this.details,
    this.clearDetails = false,
    this.scope,
    this.projectId,
    this.clearProjectId = false,
    this.conversationId,
    this.clearConversationId = false,
    this.sourceKind,
    this.sourceLabel,
    this.clearSourceLabel = false,
    this.sourceAgentRunId,
    this.clearSourceAgentRunId = false,
    this.sourceProjectFileId,
    this.clearSourceProjectFileId = false,
    this.sourceWorkspaceFileId,
    this.clearSourceWorkspaceFileId = false,
    this.provenance,
    this.clearProvenance = false,
    this.confidence,
    this.confidenceReason,
    this.clearConfidenceReason = false,
    this.includeInHydration,
    this.status,
  });

  final AgentMemoryType? type;
  final String? title;
  final String? summary;
  final Map<String, dynamic>? details;
  final bool clearDetails;
  final AgentMemoryScope? scope;
  final int? projectId;
  final bool clearProjectId;
  final int? conversationId;
  final bool clearConversationId;
  final AgentMemorySourceKind? sourceKind;
  final String? sourceLabel;
  final bool clearSourceLabel;
  final int? sourceAgentRunId;
  final bool clearSourceAgentRunId;
  final int? sourceProjectFileId;
  final bool clearSourceProjectFileId;
  final int? sourceWorkspaceFileId;
  final bool clearSourceWorkspaceFileId;
  final Map<String, dynamic>? provenance;
  final bool clearProvenance;
  final double? confidence;
  final String? confidenceReason;
  final bool clearConfidenceReason;
  final bool? includeInHydration;
  final AgentMemoryStatus? status;
}

class AgentMemoryHydrationScope {
  const AgentMemoryHydrationScope({
    required this.scope,
    this.projectId,
    this.conversationId,
    this.includeGlobal = true,
  });

  const AgentMemoryHydrationScope.global()
    : scope = AgentMemoryScope.global,
      projectId = null,
      conversationId = null,
      includeGlobal = true;

  const AgentMemoryHydrationScope.project({
    required int this.projectId,
    this.includeGlobal = true,
  }) : scope = AgentMemoryScope.project,
       conversationId = null;

  const AgentMemoryHydrationScope.conversation({
    required int this.conversationId,
    this.projectId,
    this.includeGlobal = true,
  }) : scope = AgentMemoryScope.conversation;

  final AgentMemoryScope scope;
  final int? projectId;
  final int? conversationId;
  final bool includeGlobal;

  @override
  bool operator ==(Object other) {
    return other is AgentMemoryHydrationScope &&
        scope == other.scope &&
        projectId == other.projectId &&
        conversationId == other.conversationId &&
        includeGlobal == other.includeGlobal;
  }

  @override
  int get hashCode =>
      Object.hash(scope, projectId, conversationId, includeGlobal);
}

class AgentMemoryHydrationLimits {
  const AgentMemoryHydrationLimits({
    this.limit = AgentMemoryLimits.defaultHydrationLimit,
  });

  final int limit;

  @override
  bool operator ==(Object other) {
    return other is AgentMemoryHydrationLimits && limit == other.limit;
  }

  @override
  int get hashCode => limit.hashCode;
}

class AgentMemoryHydrationRequest {
  const AgentMemoryHydrationRequest({
    required this.scope,
    this.limits = const AgentMemoryHydrationLimits(),
    this.relevanceQuery,
  });

  final AgentMemoryHydrationScope scope;
  final AgentMemoryHydrationLimits limits;
  final String? relevanceQuery;

  @override
  bool operator ==(Object other) {
    return other is AgentMemoryHydrationRequest &&
        scope == other.scope &&
        limits == other.limits &&
        relevanceQuery == other.relevanceQuery;
  }

  @override
  int get hashCode => Object.hash(scope, limits, relevanceQuery);
}

class AgentMemoryHydrationEntry {
  const AgentMemoryHydrationEntry({
    required this.type,
    required this.title,
    required this.summary,
    required this.scope,
    required this.status,
    required this.confidence,
  });

  final AgentMemoryType type;
  final String title;
  final String summary;
  final AgentMemoryScope scope;
  final AgentMemoryStatus status;
  final double confidence;

  Map<String, dynamic> toJson() => {
    'type': type.name,
    'title': title,
    'summary': summary,
    'scope': scope.name,
    'status': status.name,
    'confidence': confidence,
  };
}

bool _setEquals<T>(Set<T>? left, Set<T>? right) {
  if (identical(left, right)) return true;
  if (left == null || right == null || left.length != right.length) {
    return false;
  }
  return left.every(right.contains);
}

int _setHash<T>(Set<T>? values) {
  if (values == null) return 0;
  final hashes = values.map((value) => value.hashCode).toList()..sort();
  return Object.hashAll(hashes);
}
