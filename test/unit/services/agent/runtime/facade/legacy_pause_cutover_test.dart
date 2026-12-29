// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/tools/tool_models.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  test('a parked legacy run is settled at cutover without executing', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final runs = AgentRunRepository(db);
    final orchestrator = AgentOrchestratorService(runRepository: runs);
    final run = await runs.createRun(
      query: 'Historical task',
      title: 'Historical task',
      runType: 'research',
    );
    await runs.updateRun(id: run.id, status: AgentRunStatus.running);
    final step = await runs.createNextStep(
      runId: run.id,
      title: 'Awaiting approval',
      status: AgentRunStepStatus.running,
    );
    const call = ToolCall(
      id: 'legacy-call',
      name: 'agent_ask_user',
      arguments: {},
    );
    final digest = AgentPauseRepository.digestArguments(call.arguments);
    await runs.pauses.save(
      AgentPauseRecord(
        runId: run.id,
        accountNamespace: AgentPauseRepository.namespaceFor(
          db.localDataIdentity,
        ),
        capability: call.name,
        arguments: call.arguments,
        argumentsDigest: digest,
        payloadDigest: digest,
        permissionCategory: 'workspace_metadata_list',
        permissionScope: null,
        deadline: DateTime.now().add(const Duration(minutes: 5)),
        stepId: step.id,
        toolCallId: call.id,
        continuation: {
          'version': 1,
          'pendingTools': [call.toJson()],
        },
      ),
    );

    await orchestrator.recheckPermissionWaits();

    final settled = await runs.getRun(run.id);
    expect(settled.status, AgentRunStatus.failed);
    expect(
      runs.decodeMetadata(settled.metadata)['statusReason'],
      'legacy_runtime_retired',
    );
    expect(await runs.pauses.get(run.id), isNull);
  });
}
