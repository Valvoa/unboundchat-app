// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';

/// Exercises the separate payload approval required before a confirmed write.
Future<AgentCapabilityResult> executeAfterScopedEgressApproval({
  required Future<AgentCapabilityResult> Function() execute,
  required AgentRunRepository runRepository,
  required AgentPermissionService permissionService,
  required int runId,
  required String capabilityName,
}) async {
  final waiting = await execute();
  expect(waiting.hasError, isTrue);
  final run = await runRepository.getRun(runId);
  final permissions = AgentPermissionState.fromRunMetadata(
    runRepository.decodeMetadata(run.metadata),
  );
  final pending = permissions.pendingRequests
      .where((request) => request.capabilityName == capabilityName)
      .lastOrNull;
  expect(pending, isNotNull);
  expect(pending!.scope, matches(RegExp(r'^[0-9a-f]{64}$')));
  final approval = await permissionService.allowOnceForRun(
    runId: runId,
    category: pending.category,
    scope: pending.scope,
  );
  expect(approval.applied, isTrue);
  return execute();
}
