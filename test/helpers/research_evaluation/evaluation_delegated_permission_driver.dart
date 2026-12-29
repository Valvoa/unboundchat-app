// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';

import 'research_evaluation_harness.dart';

/// Denies unlisted direct-child requests; root controls never grant child access.
Future<List<Map<String, Object?>>> denyEvaluationDelegatedRequests({
  required ResearchEvaluationHarness harness,
  required int conversationId,
  required int parentRunId,
  required Set<String> consumed,
}) async {
  final h = harness;
  final rootScope = h.contexts.lookup(parentRunId);
  final identity = h.db.localDataIdentity;
  bool current() =>
      !h.isRetired &&
      h.facade.isTurnInProgress(conversationId) &&
      identical(h.contexts.lookup(parentRunId), rootScope) &&
      rootScope != null &&
      rootScope.token.localDataIdentity == identity &&
      rootScope.token.requestIsCurrent &&
      rootScope.token.accountWritesAllowed;
  if (!current()) return const [];
  final lease = rootScope!.token.admissionBarrier?.acquire(identity);
  try {
    final session = await h.sessions.getChatSession(conversationId);
    if (!current() || session?.activeTurnRunId != parentRunId) return const [];
    final parent = await h.runs.getRun(parentRunId);
    if (parent.runType != 'agent_v2' ||
        parent.conversationId != conversationId ||
        parent.isDeleted ||
        !{
          AgentRunStatus.running,
          AgentRunStatus.queued,
        }.contains(parent.status) ||
        h.runs.decodeMetadataWithValidity(parent.metadata).isMalformed) {
      return const [];
    }
    final children = await h.runs
        .watchActiveDelegatedRuns(
          parentRunId: parentRunId,
          conversationId: conversationId,
        )
        .first;
    final receipts = <Map<String, Object?>>[];
    for (final child in children) {
      final scope = h.contexts.lookup(child.id);
      if (!current() ||
          scope == null ||
          scope.token.localDataIdentity != identity ||
          !identical(
            scope.token.admissionBarrier,
            rootScope.token.admissionBarrier,
          ) ||
          !scope.token.requestIsCurrent ||
          !scope.token.accountWritesAllowed) {
        continue;
      }
      final decoded = h.runs.decodeMetadataWithValidity(child.metadata);
      if (decoded.isMalformed) continue;
      final state = AgentPermissionState.fromRunMetadata(decoded.metadata);
      final pause = await h.runs.pauses.get(child.id);
      if (pause == null ||
          !pause.belongsTo(identity) ||
          !pause.isStructurallyValid ||
          !DateTime.now().isBefore(pause.deadline)) {
        continue;
      }
      final category = agentPermissionCategoryFromJson(
        pause.permissionCategory,
      );
      if (category == null) continue;
      final request = state.pendingFor(category, scope: pause.permissionScope);
      if (request == null ||
          request.capabilityName != pause.capability ||
          request.isExpired(DateTime.now())) {
        continue;
      }
      final intent =
          '${pause.runId}:${pause.toolCallId}:${pause.payloadDigest}';
      if (consumed.contains(intent)) continue;
      final saved = await h.runs.pauses.get(child.id);
      final session = await h.sessions.getChatSession(conversationId);
      if (!current() ||
          session?.activeTurnRunId != parentRunId ||
          saved == null ||
          !pause.sameResumeIntent(saved)) {
        continue;
      }
      final update = await h.permissions.resolveDelegatedRequest(
        runId: child.id,
        parentRunId: parentRunId,
        request: request,
        allow: false,
        canWrite: () =>
            current() &&
            identical(h.contexts.lookup(child.id), scope) &&
            scope.token.requestIsCurrent &&
            scope.token.accountWritesAllowed,
      );
      if (update.applied) consumed.add(intent);
      receipts.add({
        'kind': 'delegated_unlisted_permission_refusal',
        'triggered': true,
        'decision': 'deny',
        'run_id': child.id,
        'parent_run_id': parentRunId,
        'conversation_id': conversationId,
        'tool_call_id': pause.toolCallId,
        'adapter_tool_call_id': pause.continuation?['toolCallId'],
        'invocation_index': pause.continuation?['invocationIndex'],
        'payload_digest': pause.payloadDigest,
        'arguments_digest': pause.argumentsDigest,
        'capability': pause.capability,
        'category': pause.permissionCategory,
        'permission_scope': pause.permissionScope,
        'effective_permission_extent': pause.permissionScope == null
            ? 'run_category'
            : 'exact_egress_scope',
        'permission_update_applied': update.applied,
        'status': update.status.name,
      });
    }
    return receipts;
  } finally {
    lease?.release();
  }
}
