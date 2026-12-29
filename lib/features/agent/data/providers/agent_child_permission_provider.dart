// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../domain/agent_permission.dart';
import '../repositories/agent_run_repository.dart';
import 'agent_run_state_provider.dart';

/// Live delegated permission requests belonging to this persisted parent.
/// Each child retains its own permission state and action identity.
final agentChildPermissionProvider = StreamProvider.autoDispose
    .family<List<AgentRunTimelineState>, String>((ref, parentSyncId) {
      final repository = ref.watch(agentRunRepositoryProvider);
      final parent = ref.watch(agentRunBySyncIdProvider(parentSyncId)).value;
      if (parent == null ||
          parent.runType != 'agent_v2' ||
          parent.conversationId == null ||
          repository.decodeMetadataWithValidity(parent.metadata).isMalformed ||
          agentRunFeatureStatusFromPersistedRun(parent) ==
              AgentRunFeatureStatus.cancelling ||
          (parent.status != AgentRunStatus.running &&
              parent.status != AgentRunStatus.queued)) {
        return Stream.value(const []);
      }
      return repository
          .watchActiveDelegatedRuns(
            parentRunId: parent.id,
            conversationId: parent.conversationId!,
          )
          .map((runs) {
            final now = DateTime.now();
            return [
              for (final child in runs)
                if (child.parentRunId == parent.id &&
                    child.runType == 'agent_v2_child' &&
                    child.syncId != null &&
                    (child.status == AgentRunStatus.running ||
                        child.status == AgentRunStatus.queued))
                  ..._pendingChild(repository, child, now),
            ];
          });
    });

Iterable<AgentRunTimelineState> _pendingChild(
  AgentRunRepository repository,
  AgentRun child,
  DateTime now,
) sync* {
  final decoded = repository.decodeMetadataWithValidity(child.metadata);
  if (decoded.isMalformed) return;
  final permissions = AgentPermissionState.fromRunMetadata(decoded.metadata);
  if (permissions.pendingRequests.isEmpty ||
      permissions.pendingRequests.any((request) => request.isExpired(now))) {
    return;
  }
  yield AgentRunTimelineState.fromRun(
    syncId: child.syncId!,
    run: child,
    steps: const [],
    permissionState: permissions,
    metadata: decoded.metadata,
    now: now,
  );
}
