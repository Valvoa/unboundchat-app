// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart' show AgentRun;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/tools/tool_models.dart';

import '../../../../../helpers/runtime_privacy_fixture.dart';
import '../../../../../helpers/test_database.dart';
import 'runtime_facade_harness.dart';

/// A resumed pause reads only the consent admission from the provider.
class _ProviderService extends Fake implements AgentModelService {
  @override
  AiTransferClientAdmission? get consentAdmission => null;
}

const _arguments = <String, dynamic>{
  'question': 'Send this one?',
  'choices': ['Yes', 'No'],
};
const _category = AgentPermissionCategory.workspaceMetadataList;

Map<String, dynamic> _toolCall(String id, Map<String, dynamic> arguments) =>
    ToolCall(
      id: id,
      name: agentAskUserCapabilityName,
      arguments: arguments,
    ).toJson();

void main() {
  late AgentRunRepository runs;
  late AgentOrchestratorService orchestrator;
  late AgentCapabilityKernel kernel;
  final scope = AgentCapabilityExecutionScope(
    runtimeTier: AgentCapabilityTier.agent,
    advertisedCapabilityNames: const {agentAskUserCapabilityName},
  );

  setUp(() {
    final db = createTestDatabase();
    addTearDown(db.close);
    runs = AgentRunRepository(db);
    final permissions = AgentPermissionService(runs);
    kernel = AgentCapabilityKernel(
      [AgentAskUserCapability(runs)],
      runRepository: runs,
      permissionService: permissions,
    );
    orchestrator = AgentOrchestratorService(runRepository: runs);
    orchestrator.runtimeV2PrivacyPolicy = runtimePrivacyPolicyFixture;
    orchestrator.runtimeV2ModelResolver = (_) async => _ProviderService();
  });

  /// An answered question and its pause, both saved before call-keyed scopes.
  Future<AgentRun> legacyAnsweredPause() async {
    final run = await runs.createRun(
      query: 'Send items',
      title: 'Send items',
      runType: 'agent_v2',
    );
    await runs.updateRun(id: run.id, status: AgentRunStatus.running);
    final legacyScope =
        'q-${sha256.convert(utf8.encode('${run.id}:${jsonEncode(_arguments)}'))}';
    await runs.updateMetadata(
      id: run.id,
      update: (current) {
        current[agentPermissionsMetadataKey] =
            AgentPermissionState.fromRunMetadata(current)
                .requestConfirmation(
                  category: _category,
                  capabilityName: agentAskUserCapabilityName,
                  requestedAt: DateTime.now().toUtc(),
                  scope: legacyScope,
                )
                .toJson();
        current[agentQuestionMetadataKey] = {
          'question': _arguments['question'],
          'options': _arguments['choices'],
          'allow_free_text': true,
          'scope': legacyScope,
          'answer': 'Yes',
        };
        return current;
      },
    );
    await AgentPermissionService(
      runs,
    ).allowOnceForRun(runId: run.id, category: _category, scope: legacyScope);
    final digest = AgentPauseRepository.digestArguments(_arguments);
    await runs.pauses.save(
      AgentPauseRecord(
        runId: run.id,
        accountNamespace: AgentPauseRepository.namespaceFor(
          runs.localDataIdentity,
        ),
        capability: agentAskUserCapabilityName,
        arguments: _arguments,
        argumentsDigest: digest,
        payloadDigest: digest,
        permissionCategory: _category.jsonName,
        permissionScope: legacyScope,
        deadline: DateTime.now().add(const Duration(minutes: 5)),
        stepId: -1,
        toolCallId: 'call_a#0',
        continuation: {
          'version': 2,
          'sessionUuid': 'session',
          'promptFingerprint': 'fingerprint',
          'pendingTools': [
            {
              'id': 'call_a#0',
              'type': 'function',
              'function': {
                'name': agentAskUserCapabilityName,
                'arguments': jsonEncode(_arguments),
              },
            },
          ],
          'model': {
            'id': harnessModel.id,
            'name': harnessModel.name,
            'provider': harnessModel.provider.name,
          },
        },
      ),
    );
    return runs.getRun(run.id);
  }

  Future<AgentCapabilityResult> invoke(
    AgentRun run,
    AgentRunCancellationToken token,
    Map<String, dynamic> toolCall,
  ) => orchestrator.runtimeV2Invoke(
    run: run,
    model: harnessModel,
    kernel: kernel,
    scope: scope,
    kernelToolCall: toolCall,
    token: token,
    trustedUrlFetchHosts: const {},
    pauseContinuation: () => {'version': 2},
  );

  /// Resumes the saved pause strictly and returns what the resumed call got.
  Future<Object> resume(AgentRun run, Map<String, dynamic> toolCall) async {
    final outcome = Completer<Object>();
    orchestrator.runtimeV2PauseResumer = (ticket) async {
      try {
        outcome.complete(await invoke(ticket.run, ticket.token, toolCall));
      } on Object catch (error) {
        outcome.complete(error);
      }
    };
    await orchestrator.recheckPermissionWaits();
    return outcome.future.timeout(const Duration(seconds: 5));
  }

  test(
    'a strict resume delivers a pre-update answer once, then asks again',
    () async {
      final run = await legacyAnsweredPause();

      final resumed = await resume(run, _toolCall('call_a#0', _arguments));

      expect(resumed, isA<AgentCapabilityResult>());
      expect((resumed as AgentCapabilityResult).data['answer'], 'Yes');
      final after = await runs.getRun(run.id);
      expect(after.status, AgentRunStatus.running);

      // An identical question from a new tool call in the same run.
      final token = AgentRunCancellationToken(
        runId: run.id,
        syncId: run.syncId!,
        initialMaxToolIterations: 10,
      );
      final later = invoke(after, token, _toolCall('call_b#0', _arguments));
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      AgentPauseRecord? pause;
      while ((pause = await runs.pauses.get(run.id))?.toolCallId !=
          'call_b#0') {
        if (DateTime.now().isAfter(deadline)) fail('No new question opened');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final metadata = runs.decodeMetadata(
        (await runs.getRun(run.id)).metadata,
      );
      final question = metadata[agentQuestionMetadataKey] as Map;
      expect(question, isNot(contains('answer')));
      expect(question['scope'], pause!.permissionScope);
      token.cancel();
      await expectLater(later, throwsA(anything));
    },
  );

  test('a strict resume with a changed payload still fails closed', () async {
    final run = await legacyAnsweredPause();

    final resumed = await resume(
      run,
      _toolCall('call_a#0', {..._arguments, 'question': 'Send all?'}),
    );

    expect(resumed, isA<RuntimeV2RunSettledException>());
    final settled = await runs.getRun(run.id);
    expect(settled.status, AgentRunStatus.failed);
    expect(
      runs.decodeMetadata(settled.metadata)[AgentRunLifecycle.statusReason],
      'permission_payload_changed',
    );
  });
}
