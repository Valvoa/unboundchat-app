// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../services/agent/agent_run_lifecycle.dart';
import '../../../projects/data/repositories/project_repository.dart';
import '../../domain/agent_continuation_state.dart';
import '../../domain/agent_permission.dart';
import '../repositories/agent_run_repository.dart';
import '../repositories/agent_workspace_repository.dart';
import 'agent_run_state_provider.dart';

final agentConversationRunHistoryProvider = StreamProvider.autoDispose
    .family<List<AgentRunHistoryEntry>, int>((ref, conversationId) {
      final repository = ref.watch(agentRunRepositoryProvider);
      return repository.watchConversationRuns(conversationId).map((runs) {
        return runs
            // Reusable chat-tier tool runs (runType 'chat') back normal-chat
            // tool-calling via the capability kernel; they are not agentic
            // runs and must never appear in the agent run-history UI.
            .where((run) => run.runType != 'chat')
            .map((run) => AgentRunHistoryEntry.fromRun(repository, run))
            .toList(growable: false);
      });
    });

final agentRunDetailProvider = StreamProvider.autoDispose
    .family<AgentRunDetailState?, int>((ref, runId) {
      final repository = ref.watch(agentRunRepositoryProvider);
      return repository.watchRun(runId).map((run) {
        if (run == null) return null;
        return AgentRunDetailState.fromRun(repository, run);
      });
    });

final agentRunHistoryStepsProvider = StreamProvider.autoDispose
    .family<List<AgentRunStep>, int>((ref, runId) {
      return ref.watch(agentRunRepositoryProvider).watchSteps(runId);
    });

final agentRunHistorySourcesProvider = StreamProvider.autoDispose
    .family<List<AgentRunSource>, int>((ref, runId) {
      return ref.watch(agentRunRepositoryProvider).watchSources(runId);
    });

final agentRunHistoryWorkspaceFilesProvider = StreamProvider.autoDispose
    .family<List<AgentWorkspaceFile>, int>((ref, runId) {
      return ref.watch(agentWorkspaceRepositoryProvider).watchFiles(runId);
    });

final agentRunProjectFileRevisionsProvider = StreamProvider.autoDispose
    .family<List<AgentRunProjectFileRevision>, int>((ref, runId) {
      return ref
          .watch(projectRepositoryProvider)
          .watchAgentRunFileRevisions(runId);
    });

class AgentRunHistoryEntry {
  const AgentRunHistoryEntry({
    required this.run,
    required this.status,
    required this.permissionState,
    required this.querySummary,
    required this.queryByteCount,
    required this.safeError,
    required this.parentRunSyncId,
    required this.continuationKind,
    required this.continuationSummary,
    required this.refinementSummary,
    required this.continuationState,
    required this.continuationTextByteCount,
    required this.copiedWorkspaceFileCount,
    required this.copiedSourceCount,
  });

  factory AgentRunHistoryEntry.fromRun(
    AgentRunRepository repository,
    AgentRun run,
  ) {
    final decoded = repository.decodeMetadataWithValidity(run.metadata);
    final metadata = decoded.metadata;
    final permissionState = decoded.isMalformed
        ? AgentPermissionState.failClosed()
        : AgentPermissionState.fromRunMetadata(metadata);
    final syncId = run.syncId ?? run.id.toString();
    final status = AgentRunTimelineState.fromRun(
      syncId: syncId,
      run: run,
      steps: const [],
      permissionState: permissionState,
      metadata: metadata,
    ).status;
    return AgentRunHistoryEntry(
      run: run,
      status: status,
      permissionState: permissionState,
      querySummary: _safeLine(run.query, maxChars: 180),
      queryByteCount: _metadataInt(metadata['queryByteCount']),
      safeError: _safeLine(
        metadata[AgentRunLifecycle.safeMessage]?.toString() ?? run.errorMessage,
        maxChars: 220,
      ),
      parentRunSyncId: _safeId(metadata[AgentRunLifecycle.parentRunSyncId]),
      continuationKind: _safeLine(
        metadata[AgentRunLifecycle.continuationKind]?.toString(),
        maxChars: 32,
      ),
      continuationSummary: _safeLine(
        metadata[AgentRunLifecycle.continuationSummary]?.toString(),
        maxChars: 180,
      ),
      refinementSummary: _safeLine(
        metadata[AgentRunLifecycle.refinementSummary]?.toString(),
        maxChars: 180,
      ),
      continuationState: AgentContinuationState.fromMetadata(metadata),
      continuationTextByteCount: _metadataInt(
        metadata[AgentRunLifecycle.continuationTextByteCount],
      ),
      copiedWorkspaceFileCount: _metadataInt(
        metadata['copiedWorkspaceFileCount'],
      ),
      copiedSourceCount: _metadataInt(metadata['copiedSourceCount']),
    );
  }

  final AgentRun run;
  final AgentRunFeatureStatus status;
  final AgentPermissionState permissionState;
  final String? querySummary;
  final int? queryByteCount;
  final String? safeError;
  final String? parentRunSyncId;
  final String? continuationKind;
  final String? continuationSummary;
  final String? refinementSummary;
  final AgentContinuationState? continuationState;
  final int? continuationTextByteCount;
  final int? copiedWorkspaceFileCount;
  final int? copiedSourceCount;

  int get id => run.id;

  String get syncId => run.syncId ?? run.id.toString();

  String get title => _safeLine(run.title, maxChars: 160) ?? 'Agent run';

  DateTime get createdAt => run.createdAt;

  DateTime? get completedAt => run.completedAt;

  bool get isRefinement =>
      continuationKind == AgentRunLifecycle.continuationKindRefine;

  bool get isRetry =>
      continuationKind == AgentRunLifecycle.continuationKindRetry;

  String? get continuationDisplaySummary =>
      refinementSummary ?? continuationSummary;

  bool get canCancel =>
      status == AgentRunFeatureStatus.queued ||
      status == AgentRunFeatureStatus.running ||
      status == AgentRunFeatureStatus.retrying ||
      status == AgentRunFeatureStatus.waitingForPermission ||
      status == AgentRunFeatureStatus.waitingForFeedback ||
      status == AgentRunFeatureStatus.browserRecoveryNeeded ||
      status == AgentRunFeatureStatus.confirmationNeeded ||
      status == AgentRunFeatureStatus.cancelling;

  bool get canContinue =>
      status == AgentRunFeatureStatus.interruptedRecoverable ||
      status == AgentRunFeatureStatus.cancelled ||
      status == AgentRunFeatureStatus.failed ||
      status == AgentRunFeatureStatus.completed;
}

class AgentRunDetailState extends AgentRunHistoryEntry {
  const AgentRunDetailState({
    required super.run,
    required super.status,
    required super.permissionState,
    required super.querySummary,
    required super.queryByteCount,
    required super.safeError,
    required super.parentRunSyncId,
    required super.continuationKind,
    required super.continuationSummary,
    required super.refinementSummary,
    required super.continuationState,
    required super.continuationTextByteCount,
    required super.copiedWorkspaceFileCount,
    required super.copiedSourceCount,
  });

  factory AgentRunDetailState.fromRun(
    AgentRunRepository repository,
    AgentRun run,
  ) {
    final entry = AgentRunHistoryEntry.fromRun(repository, run);
    return AgentRunDetailState(
      run: entry.run,
      status: entry.status,
      permissionState: entry.permissionState,
      querySummary: entry.querySummary,
      queryByteCount: entry.queryByteCount,
      safeError: entry.safeError,
      parentRunSyncId: entry.parentRunSyncId,
      continuationKind: entry.continuationKind,
      continuationSummary: entry.continuationSummary,
      refinementSummary: entry.refinementSummary,
      continuationState: entry.continuationState,
      continuationTextByteCount: entry.continuationTextByteCount,
      copiedWorkspaceFileCount: entry.copiedWorkspaceFileCount,
      copiedSourceCount: entry.copiedSourceCount,
    );
  }
}

int? _metadataInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

String? _safeId(Object? value) {
  final text = _safeLine(value?.toString(), maxChars: 80);
  if (text == null) return null;
  final valid = RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(text);
  return valid ? text : null;
}

String? _safeLine(String? value, {int maxChars = 220}) {
  final raw = value?.trim();
  if (raw == null || raw.isEmpty) return null;
  if (raw.startsWith('{') || RegExp(r'^\[\s*["{\[]').hasMatch(raw)) {
    return null;
  }
  final firstLine = raw.split(RegExp(r'[\r\n]+')).first.trim();
  if (RegExp(
    r'(^|[\s"\(])([A-Za-z]:\\|\\\\|/Users/|/home/|/var/|/tmp/)',
  ).hasMatch(firstLine)) {
    return null;
  }
  final collapsed = firstLine
      .replaceAll(RegExp(r'[\x00-\x1F]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (collapsed.isEmpty) return null;
  return collapsed.length <= maxChars
      ? collapsed
      : '${collapsed.substring(0, maxChars - 1)}...';
}
