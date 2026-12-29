// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';

enum AgentLiveTraceStatus { running, completed, failed, skipped }

enum AgentModelStreamDeltaKind {
  modelReasoning('model_reasoning'),
  finalAnswerDelta('final_answer_delta');

  const AgentModelStreamDeltaKind(this.wireName);

  final String wireName;
}

/// Raw model text carried only by the in-memory live-trace snapshot stream.
class AgentModelStreamDelta {
  const AgentModelStreamDelta({
    required this.kind,
    required this.turnIndex,
    required this.textDelta,
  });

  final AgentModelStreamDeltaKind kind;
  final int turnIndex;
  final String textDelta;
}

class AgentRunLiveTraceEntry {
  const AgentRunLiveTraceEntry({
    required this.id,
    required this.action,
    required this.status,
    required this.startedAt,
    this.capability,
    this.parameters = const <String, Object?>{},
    this.result = const <String, Object?>{},
    this.completedAt,
  });

  final String id;
  final String action;
  final String? capability;
  final AgentLiveTraceStatus status;
  final Map<String, Object?> parameters;
  final Map<String, Object?> result;
  final DateTime startedAt;
  final DateTime? completedAt;

  AgentRunLiveTraceEntry copyWith({
    String? action,
    String? capability,
    AgentLiveTraceStatus? status,
    Map<String, Object?>? parameters,
    Map<String, Object?>? result,
    DateTime? completedAt,
  }) {
    return AgentRunLiveTraceEntry(
      id: id,
      action: action ?? this.action,
      capability: capability ?? this.capability,
      status: status ?? this.status,
      parameters: parameters ?? this.parameters,
      result: result ?? this.result,
      startedAt: startedAt,
      completedAt: completedAt ?? this.completedAt,
    );
  }
}

class AgentRunLiveTraceSnapshot {
  const AgentRunLiveTraceSnapshot({
    required this.runSyncId,
    required this.entries,
    required this.updatedAt,
    this.modelDeltas = const <AgentModelStreamDelta>[],
    this.currentModelTurnIndex,
  });

  factory AgentRunLiveTraceSnapshot.empty(String runSyncId) {
    return AgentRunLiveTraceSnapshot(
      runSyncId: runSyncId,
      entries: const <AgentRunLiveTraceEntry>[],
      modelDeltas: const <AgentModelStreamDelta>[],
      currentModelTurnIndex: null,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
    );
  }

  final String runSyncId;
  final List<AgentRunLiveTraceEntry> entries;
  final List<AgentModelStreamDelta> modelDeltas;
  final int? currentModelTurnIndex;
  final DateTime updatedAt;

  bool get isEmpty => entries.isEmpty && modelDeltas.isEmpty;

  int? get latestModelTurnIndex {
    if (currentModelTurnIndex case final turnIndex?) return turnIndex;
    if (modelDeltas.isEmpty) return null;
    return modelDeltas.last.turnIndex;
  }

  String modelTextForLatestTurn(AgentModelStreamDeltaKind kind) {
    final turnIndex = latestModelTurnIndex;
    if (turnIndex == null) return '';
    final text = StringBuffer();
    for (final delta in modelDeltas) {
      if (delta.turnIndex == turnIndex && delta.kind == kind) {
        text.write(delta.textDelta);
      }
    }
    return text.toString();
  }

  AgentRunLiveTraceSnapshot upsert(AgentRunLiveTraceEntry entry) {
    final next = List<AgentRunLiveTraceEntry>.from(entries);
    final index = next.indexWhere((candidate) => candidate.id == entry.id);
    if (index >= 0) {
      next[index] = entry;
    } else {
      next.add(entry);
    }
    return AgentRunLiveTraceSnapshot(
      runSyncId: runSyncId,
      entries: List.unmodifiable(next),
      modelDeltas: modelDeltas,
      currentModelTurnIndex: currentModelTurnIndex,
      updatedAt: DateTime.now(),
    );
  }

  AgentRunLiveTraceSnapshot beginModelTurn(int turnIndex) {
    return AgentRunLiveTraceSnapshot(
      runSyncId: runSyncId,
      entries: entries,
      modelDeltas: modelDeltas,
      currentModelTurnIndex: turnIndex,
      updatedAt: DateTime.now(),
    );
  }

  AgentRunLiveTraceSnapshot appendModelDelta(AgentModelStreamDelta delta) {
    return AgentRunLiveTraceSnapshot(
      runSyncId: runSyncId,
      entries: entries,
      modelDeltas: List.unmodifiable(<AgentModelStreamDelta>[
        ...modelDeltas,
        delta,
      ]),
      currentModelTurnIndex: delta.turnIndex,
      updatedAt: DateTime.now(),
    );
  }

  AgentRunLiveTraceEntry? entry(String id) {
    for (final entry in entries) {
      if (entry.id == id) return entry;
    }
    return null;
  }
}

class AgentRunStats {
  const AgentRunStats({
    required this.documentsRead,
    required this.filesModified,
    required this.sitesVisited,
    required this.searches,
    required this.toolsUsed,
    this.duration,
  });

  factory AgentRunStats.fromRun({
    required AgentRun run,
    required List<AgentRunStep> steps,
    required List<AgentRunSource> sources,
    required List<AgentWorkspaceFile> workspaceFiles,
  }) {
    final capabilitySteps = steps
        .where((step) => step.status == AgentRunStepStatus.completed)
        .where((step) => _isCapabilityStep(step))
        .toList(growable: false);
    final searches = capabilitySteps
        .where((step) => _searchCapabilities.contains(step.capability))
        .length;
    final documentsRead = capabilitySteps
        .where((step) => _readCapabilities.contains(step.capability))
        .length;
    final filesModified = workspaceFiles
        .where((file) => file.kind == AgentWorkspaceFileKind.artifact)
        .length;
    final sitesVisited = sources
        .where((source) => source.sourceKind == AgentRunSourceKind.web)
        .length;
    final completedAt = run.completedAt;
    return AgentRunStats(
      documentsRead: documentsRead,
      filesModified: filesModified,
      sitesVisited: sitesVisited,
      searches: searches,
      toolsUsed: capabilitySteps.length,
      duration: completedAt?.difference(run.createdAt),
    );
  }

  final int documentsRead;
  final int filesModified;
  final int sitesVisited;
  final int searches;
  final int toolsUsed;
  final Duration? duration;

  bool get hasAny =>
      documentsRead > 0 ||
      filesModified > 0 ||
      sitesVisited > 0 ||
      searches > 0 ||
      toolsUsed > 0 ||
      duration != null;
}

const _searchCapabilities = {'agent_web_search', 'agent_web_research_sources'};

const _readCapabilities = {
  'agent_workspace_read_file',
  'agent_workspace_extract_document',
  'agent_workspace_summarize_document',
  'agent_workspace_parse_csv',
  'agent_workspace_profile_table',
  'agent_workspace_query_table',
  'agent_workspace_transform_table',
  'agent_workspace_parse_json',
  'agent_project_document_outline',
  'agent_project_compare_document_versions',
};

bool _isCapabilityStep(AgentRunStep step) {
  final capability = step.capability;
  if (capability == null || !capability.startsWith('agent_')) return false;
  if (capability == 'agent_orchestrator') return false;
  if (capability == 'agent_orchestrator_model_turn') return false;
  return _hasCapabilityAudit(step);
}

bool _hasCapabilityAudit(AgentRunStep step) {
  final raw = step.outputJson ?? step.inputJson;
  if (raw == null || raw.isEmpty) return false;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw const FormatException('Expected trace metadata object');
    }
    return decoded.containsKey('permissionDecision') ||
        decoded.containsKey('resultKeys') ||
        decoded.containsKey('argumentKeys');
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.agentLiveTraceMetadataTrace,
      error: error,
      stackTrace: stackTrace,
    );
    return false;
  }
}
