// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';

import '../../../helpers/test_database.dart';

void main() {
  test('a stopped parent cannot receive a late child approval', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = AgentRunRepository(db);
    final parent = await repository.createRun(
      query: 'Review',
      title: 'Review',
      runType: 'agent_v2',
    );
    final pending =
        agentPermissionStateForAutonomy(
          AgentAutonomyMode.askEveryTime,
        ).requestConfirmation(
          category: AgentPermissionCategory.codeExecution,
          capabilityName: 'v2_execute_code',
          requestedAt: DateTime.now(),
        );
    final child = await repository.createRun(
      query: 'Review part',
      title: 'Review part',
      runType: 'agent_v2_child',
      parentRunId: parent.id,
      metadata: {agentPermissionsMetadataKey: pending.toJson()},
    );
    await repository.updateRun(id: parent.id, status: AgentRunStatus.cancelled);
    final result = await AgentPermissionService(repository).allowOnceForRun(
      runId: child.id,
      category: AgentPermissionCategory.codeExecution,
    );
    expect(result.applied, isFalse);
    final stored = await repository.getRun(child.id);
    expect(stored.metadata, child.metadata);
  });

  for (final allow in [true, false]) {
    test('exact child request resolves with allow=$allow', () async {
      final f = await _fixture();
      final result = await f.service.resolveDelegatedRequest(
        runId: f.child.id,
        parentRunId: f.parent.id,
        request: f.request,
        allow: allow,
      );
      expect(result.applied, isTrue);
      final stored = await f.repository.getRun(f.child.id);
      final permissions = AgentPermissionState.fromRunMetadata(
        f.repository.decodeMetadata(stored.metadata),
      );
      expect(permissions.pendingRequests, isEmpty);
      expect(
        permissions.decisionFor(f.request.category),
        allow ? AgentPermissionDecision.allow : AgentPermissionDecision.deny,
      );
      expect(
        (await f.repository.getRun(f.parent.id)).metadata,
        f.parent.metadata,
      );
    });
  }

  test('a replaced request cannot be granted by its stale control', () async {
    final f = await _fixture();
    final replacement =
        agentPermissionStateForAutonomy(
          AgentAutonomyMode.askEveryTime,
        ).requestConfirmation(
          category: f.request.category,
          capabilityName: f.request.capabilityName,
          requestedAt: f.request.requestedAt.add(const Duration(seconds: 1)),
        );
    await f.repository.updatePermissionState(
      id: f.child.id,
      permissionState: replacement,
    );
    final before = await f.repository.getRun(f.child.id);
    final result = await f.service.resolveDelegatedRequest(
      runId: f.child.id,
      parentRunId: f.parent.id,
      request: f.request,
      allow: true,
    );
    expect(result.applied, isFalse);
    final stored = await f.repository.getRun(f.child.id);
    final state = AgentPermissionState.fromRunMetadata(
      f.repository.decodeMetadata(stored.metadata),
    );
    expect(
      state.pendingRequests.single.requestKey,
      replacement.pendingRequests.single.requestKey,
    );
    expect(state.grants, replacement.grants);
    expect(state.grants, isNot(contains(f.request.category)));
    // Permission-clock observation can advance, but the decision cannot.
    expect(stored.status, before.status);
  });

  test('a control for another parent cannot grant this child', () async {
    final f = await _fixture();
    final other = await f.repository.createRun(
      query: 'Other',
      title: 'Other',
      runType: 'agent_v2',
    );
    final result = await f.service.resolveDelegatedRequest(
      runId: f.child.id,
      parentRunId: other.id,
      request: f.request,
      allow: true,
    );
    expect(result.applied, isFalse);
    expect((await f.repository.getRun(f.child.id)).metadata, f.child.metadata);
  });

  test('an account fence prevents any child permission update', () async {
    final f = await _fixture();
    final result = await f.service.resolveDelegatedRequest(
      runId: f.child.id,
      parentRunId: f.parent.id,
      request: f.request,
      allow: true,
      canWrite: () => false,
    );
    expect(result.applied, isFalse);
    expect((await f.repository.getRun(f.child.id)).metadata, f.child.metadata);
  });

  test(
    'a fence raised during permission inspection refuses the grant',
    () async {
      final f = await _fixture();
      var checks = 0;
      final result = await f.service.resolveDelegatedRequest(
        runId: f.child.id,
        parentRunId: f.parent.id,
        request: f.request,
        allow: true,
        canWrite: () => ++checks == 1,
      );
      expect(result.applied, isFalse);
      expect(
        (await f.repository.getRun(f.child.id)).metadata,
        f.child.metadata,
      );
      expect(checks, greaterThan(1));
    },
  );
}

Future<
  ({
    AgentRunRepository repository,
    AgentPermissionService service,
    AgentRun parent,
    AgentRun child,
    AgentPermissionRequest request,
  })
>
_fixture() async {
  final db = createTestDatabase();
  addTearDown(db.close);
  final repository = AgentRunRepository(db);
  final parent = await repository.createRun(
    query: 'Review',
    title: 'Review',
    runType: 'agent_v2',
  );
  final pending =
      agentPermissionStateForAutonomy(
        AgentAutonomyMode.askEveryTime,
      ).requestConfirmation(
        category: AgentPermissionCategory.codeExecution,
        capabilityName: 'v2_execute_code',
        requestedAt: DateTime.now(),
      );
  final child = await repository.createRun(
    query: 'Review part',
    title: 'Review part',
    runType: 'agent_v2_child',
    parentRunId: parent.id,
    metadata: {agentPermissionsMetadataKey: pending.toJson()},
  );
  return (
    repository: repository,
    service: AgentPermissionService(repository),
    parent: parent,
    child: child,
    request: pending.pendingRequests.single,
  );
}
