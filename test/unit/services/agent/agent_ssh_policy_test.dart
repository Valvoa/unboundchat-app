// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';

import '../../../helpers/test_database.dart';

const _writes = <String>{
  'exec',
  'shell_write',
  'sftp_upload',
  'sftp_mutate',
  'forward_start',
  'job_start',
  'job_stop',
  'write_file',
};

void main() {
  test('SSH asks by mode, action, chat trust, and run type', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = AgentRunRepository(db);
    final service = AgentPermissionService(repository);

    for (final mode in AgentAutonomyMode.values) {
      for (final trusted in [false, true]) {
        for (final action in [
          ..._writes,
          'list_targets',
          'shell_read',
          'sftp_list',
          'sftp_download',
          'read_file',
          'job_status',
        ]) {
          final capability = AgentCapabilityDefinition(
            name: 'agent_ssh_$action',
            description: action,
            parameters: const {'type': 'object'},
            requiredPermissionCategory: AgentPermissionCategory.sshAccess,
            egress: const [
              AgentEgressField(
                argument: 'command',
                kind: AgentEgressKind.requestBody,
              ),
            ],
            purity: AgentCapabilityPurity.sideEffecting,
            costClass: AgentCapabilityCostClass.expensive,
          );
          final run = await repository.createRun(
            query: 'test',
            title: 'test',
            metadata: {
              agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
                mode,
              ).toJson(),
              'agentChatSettings': {
                'sshTrustedTargetIds': trusted ? ['target-1'] : <String>[],
              },
            },
          );
          final result = service.check(
            run: run,
            capability: capability,
            arguments: const {'target_id': 'target-1', 'command': 'echo hi'},
          );
          final asks =
              _writes.contains(action) &&
              (mode == AgentAutonomyMode.askEveryTime ||
                  (mode == AgentAutonomyMode.semiAutonomous && !trusted));
          expect(
            result.decision,
            asks
                ? AgentPermissionDecision.needsConfirmation
                : AgentPermissionDecision.allow,
            reason: '$mode $trusted $action',
          );
          if (asks) expect(result.scope, hasLength(64));
        }
      }
    }

    const capability = AgentCapabilityDefinition(
      name: 'agent_ssh_exec',
      description: 'Execute',
      parameters: {'type': 'object'},
      requiredPermissionCategory: AgentPermissionCategory.sshAccess,
      egress: [
        AgentEgressField(
          argument: 'command',
          kind: AgentEgressKind.requestBody,
        ),
      ],
      purity: AgentCapabilityPurity.sideEffecting,
      costClass: AgentCapabilityCostClass.expensive,
    );
    for (final runType in ['chat', 'research']) {
      final run = await repository.createRun(
        query: 'test',
        title: 'test',
        runType: runType,
        metadata: runType == 'chat'
            ? {
                agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
                  AgentAutonomyMode.askEveryTime,
                ).toJson(),
              }
            : null,
      );
      expect(
        service
            .check(
              run: run,
              capability: capability,
              arguments: const {'target_id': 'target-1', 'command': 'echo hi'},
            )
            .decision,
        AgentPermissionDecision.allow,
        reason: runType,
      );
    }
  });

  test(
    'a saved SSH approval only resumes the same target and command',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = AgentRunRepository(db);
      final service = AgentPermissionService(repository);
      const capability = AgentCapabilityDefinition(
        name: 'agent_ssh_exec',
        description: 'Execute',
        parameters: {'type': 'object'},
        requiredPermissionCategory: AgentPermissionCategory.sshAccess,
        egress: [
          AgentEgressField(
            argument: 'command',
            kind: AgentEgressKind.requestBody,
          ),
        ],
        purity: AgentCapabilityPurity.sideEffecting,
        costClass: AgentCapabilityCostClass.expensive,
      );
      final run = await repository.createRun(
        query: 'test',
        title: 'test',
        metadata: {
          agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
            AgentAutonomyMode.semiAutonomous,
          ).toJson(),
        },
      );
      const arguments = {'target_id': 'target-1', 'command': 'make test'};
      final first = service.check(
        run: run,
        capability: capability,
        arguments: arguments,
      );
      expect(first.decision, AgentPermissionDecision.needsConfirmation);
      await service.requestConfirmation(
        run: run,
        capability: capability,
        category: first.category,
        scope: first.scope,
      );
      final resumed = await repository.getRun(run.id);
      expect(
        service
            .check(run: resumed, capability: capability, arguments: arguments)
            .scope,
        first.scope,
      );
      final allowed = await service.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.sshAccess,
        scope: first.scope,
      );
      expect(allowed.applied, isTrue);
      final current = await repository.getRun(run.id);
      expect(
        service
            .check(run: current, capability: capability, arguments: arguments)
            .decision,
        AgentPermissionDecision.allow,
      );
      for (final changed in [
        {'target_id': 'target-2', 'command': 'make test'},
        {'target_id': 'target-1', 'command': 'make install'},
      ]) {
        expect(
          service
              .check(run: current, capability: capability, arguments: changed)
              .decision,
          AgentPermissionDecision.needsConfirmation,
        );
      }
    },
  );
}
