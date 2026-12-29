// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';

import '../../../../../helpers/test_database.dart';
import '../../../../../helpers/runtime_privacy_fixture.dart';
import 'runtime_facade_harness.dart';

class _ProviderService extends Fake implements AgentModelService {
  @override
  AiTransferClientAdmission? get consentAdmission => null;
}

class _RefusedTerminalRuns extends AgentRunRepository {
  _RefusedTerminalRuns(super.db);
  bool refuse = false;
  @override
  Future<bool> markRunTerminalIfActive({
    required int id,
    required AgentRunStatus status,
    String? progressLabel,
    String? resultMarkdown,
    String? errorMessage,
    Map<String, dynamic>? metadataPatch,
    bool clearProgressLabel = true,
  }) {
    if (refuse) {
      throw const SessionPersistenceException('synthetic_terminal_refusal');
    }
    return super.markRunTerminalIfActive(
      id: id,
      status: status,
      progressLabel: progressLabel,
      resultMarkdown: resultMarkdown,
      errorMessage: errorMessage,
      metadataPatch: metadataPatch,
      clearProgressLabel: clearProgressLabel,
    );
  }
}

Future<AgentRun> _savePause(
  AgentRunRepository runs,
  LocalDataIdentity identity, {
  int? conversationId,
}) async {
  final run = await runs.createRun(
    query: 'Synthetic parked query',
    title: 'Parked',
    runType: 'agent_v2',
    conversationId: conversationId,
    metadata: {
      agentPermissionsMetadataKey: const AgentPermissionState(
        grants: {AgentPermissionCategory.workspaceArtifactWrite},
      ).toJson(),
    },
  );
  await runs.updateRun(id: run.id, status: AgentRunStatus.running);
  const arguments = <String, dynamic>{};
  final digest = AgentPauseRepository.digestArguments(arguments);
  await runs.pauses.save(
    AgentPauseRecord(
      runId: run.id,
      accountNamespace: AgentPauseRepository.namespaceFor(identity),
      capability: 'write_file',
      arguments: arguments,
      argumentsDigest: digest,
      payloadDigest: digest,
      permissionCategory:
          AgentPermissionCategory.workspaceArtifactWrite.jsonName,
      permissionScope: null,
      deadline: DateTime.now().add(const Duration(minutes: 5)),
      stepId: -1,
      toolCallId: 'synthetic-call',
      continuation: {
        'version': 2,
        'sessionUuid': 'missing-session',
        'promptFingerprint': 'synthetic',
        'pendingTools': [
          {
            'id': 'synthetic-call',
            'type': 'function',
            'function': {'name': 'write_file', 'arguments': '{}'},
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

void main() {
  for (final boundary in ['direct cancel', 'disposal', 'replacement ABA']) {
    for (final lateFailure in [false, true]) {
      test(
        'parked $boundary settles before resolver late ${lateFailure ? 'error' : 'success'}',
        () async {
          final db = createTestDatabase();
          addTearDown(db.close);
          final runs = AgentRunRepository(db);
          final run = await _savePause(runs, db.localDataIdentity);
          final registry = AgentRunLifecycleRegistry();
          final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
          final provider = Provider(
            (ref) => AgentOrchestratorService(
              runRepository: runs,
              lifecycleRegistry: registry,
              ref: ref,
            ),
          );
          final container = ProviderContainer(
            overrides: [
              localDataWorkAdmissionBarrierProvider.overrideWithValue(barrier),
            ],
          );
          var disposed = false;
          addTearDown(() {
            if (!disposed) container.dispose();
          });
          final orchestrator = container.read(provider);
          final entered = Completer<void>();
          final release = Completer<AgentModelService?>();
          var resumes = 0;
          orchestrator.runtimeV2PrivacyPolicy = runtimePrivacyPolicyFixture;
          orchestrator.runtimeV2PauseResumer = (_) async {
            resumes++;
          };
          orchestrator.runtimeV2ModelResolver = (_) {
            if (!entered.isCompleted) entered.complete();
            return release.future;
          };
          await orchestrator.recheckPermissionWaits();
          await entered.future.timeout(const Duration(seconds: 2));
          final entry = registry.byRunId(run.id);
          expect(entry, isNotNull);
          if (boundary == 'direct cancel') {
            await orchestrator.cancelRun(run.syncId!);
          } else if (boundary == 'disposal') {
            container.dispose();
            disposed = true;
          } else {
            await barrier.closeAndWait().timeout(
              const Duration(milliseconds: 300),
            );
            barrier.open(LocalDataIdentity.authenticated('synthetic-other'));
            await barrier.closeAndWait();
            barrier.open(db.localDataIdentity);
          }
          await entry!.completion.timeout(const Duration(milliseconds: 300));
          expect((await runs.getRun(run.id)).status, AgentRunStatus.cancelled);
          if (lateFailure) {
            release.completeError(
              StateError('Synthetic late resolver failure'),
            );
          } else {
            release.complete(_ProviderService());
          }
          await Future<void>.delayed(Duration.zero);
          expect(resumes, 0);
          expect(registry.byRunId(run.id), isNull);
          expect((await runs.getRun(run.id)).status, AgentRunStatus.cancelled);
        },
      );
    }
  }

  test(
    'parked provider wait refuses a deadline that expires before claim',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final run = await _savePause(runs, db.localDataIdentity);
      var now = DateTime.now();
      final registry = AgentRunLifecycleRegistry();
      final orchestrator = AgentOrchestratorService(
        runRepository: runs,
        lifecycleRegistry: registry,
        permissionClock: () => now,
      );
      final entered = Completer<void>();
      final release = Completer<AgentModelService?>();
      var resumes = 0;
      orchestrator.runtimeV2PrivacyPolicy = runtimePrivacyPolicyFixture;
      orchestrator.runtimeV2PauseResumer = (_) async {
        resumes++;
      };
      orchestrator.runtimeV2ModelResolver = (_) {
        entered.complete();
        return release.future;
      };
      await orchestrator.recheckPermissionWaits();
      await entered.future.timeout(const Duration(seconds: 2));
      final entry = registry.byRunId(run.id)!;
      now = now.add(const Duration(minutes: 10));
      release.complete(_ProviderService());
      await entry.completion;
      expect(resumes, 0);
      final settled = await runs.getRun(run.id);
      expect(settled.status, AgentRunStatus.cancelled);
      expect(
        runs.decodeMetadata(settled.metadata)[AgentRunLifecycle.statusReason],
        AgentRunLifecycle.permissionWaitExpired,
      );
      expect((await runs.pauses.get(run.id))?.claimedAt, isNull);
    },
  );

  for (final replacement in ['refreshed deadline', 'different continuation']) {
    test(
      'atomic claim protects $replacement of the same pause arguments',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final runs = AgentRunRepository(db);
        final run = await _savePause(runs, db.localDataIdentity);
        final observed = (await runs.pauses.get(run.id))!;
        final changed = AgentPauseRecord(
          runId: observed.runId,
          accountNamespace: observed.accountNamespace,
          capability: observed.capability,
          arguments: observed.arguments,
          argumentsDigest: observed.argumentsDigest,
          payloadDigest: observed.payloadDigest,
          permissionCategory: observed.permissionCategory,
          permissionScope: observed.permissionScope,
          deadline: replacement == 'refreshed deadline'
              ? observed.deadline.add(const Duration(seconds: 1))
              : observed.deadline,
          stepId: observed.stepId,
          toolCallId: observed.toolCallId,
          continuation: replacement == 'different continuation'
              ? {...observed.continuation!, 'sessionUuid': 'new-session'}
              : observed.continuation,
        );
        await runs.pauses.save(changed);
        expect(
          await runs.pauses.claimForResume(
            expectedRun: run,
            expectedPause: observed,
            now: DateTime.now(),
            clock: DateTime.now,
            canWrite: () => true,
          ),
          isFalse,
        );
        final preserved = (await runs.pauses.get(run.id))!;
        expect(preserved.sameResumeIntent(changed), isTrue);
        expect(preserved.claimedAt, isNull);
      },
    );
  }

  test(
    'atomic claim rolls back owner revocation during its SQL write',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final run = await _savePause(runs, db.localDataIdentity);
      final observed = (await runs.pauses.get(run.id))!;
      var checks = 0;
      await expectLater(
        runs.pauses.claimForResume(
          expectedRun: run,
          expectedPause: observed,
          now: DateTime.now(),
          clock: DateTime.now,
          canWrite: () => ++checks == 1,
        ),
        throwsA(isA<AgentRunCancelledException>()),
      );
      expect(checks, 2);
      expect((await runs.pauses.get(run.id))?.claimedAt, isNull);
      expect((await runs.getRun(run.id)).status, AgentRunStatus.running);
    },
  );

  test(
    'atomic claim rolls back a deadline reached during its SQL write',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final run = await _savePause(runs, db.localDataIdentity);
      final observed = (await runs.pauses.get(run.id))!;
      var checks = 0;
      await expectLater(
        runs.pauses.claimForResume(
          expectedRun: run,
          expectedPause: observed,
          now: DateTime.now(),
          clock: () => ++checks == 1 ? DateTime.now() : observed.deadline,
          canWrite: () => true,
        ),
        throwsA(isA<AgentPauseClaimExpiredException>()),
      );
      expect(checks, 2);
      expect((await runs.pauses.get(run.id))?.claimedAt, isNull);
      expect((await runs.getRun(run.id)).status, AgentRunStatus.running);
    },
  );

  test('atomic claim refuses changed run permission authority', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final runs = AgentRunRepository(db);
    final run = await _savePause(runs, db.localDataIdentity);
    final observed = (await runs.pauses.get(run.id))!;
    await runs.updateRun(
      id: run.id,
      metadata: {
        agentPermissionsMetadataKey: const AgentPermissionState(
          denials: {AgentPermissionCategory.workspaceArtifactWrite},
        ).toJson(),
      },
    );
    expect(
      await runs.pauses.claimForResume(
        expectedRun: run,
        expectedPause: observed,
        now: DateTime.now(),
        clock: DateTime.now,
        canWrite: () => true,
      ),
      isFalse,
    );
    expect((await runs.pauses.get(run.id))?.claimedAt, isNull);
  });

  test(
    'failed facade parked cleanup retains the outer completion and drain debt',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = _RefusedTerminalRuns(db);
      final conversations = ConversationRepositoryImpl(db);
      final conversation = await conversations.createConversation(
        title: 'Synthetic parked chat',
      );
      final run = await _savePause(
        runs,
        db.localDataIdentity,
        conversationId: conversation.id,
      );
      final registry = AgentRunLifecycleRegistry();
      final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
      final provider = Provider(
        (ref) => AgentOrchestratorService(
          runRepository: runs,
          lifecycleRegistry: registry,
          ref: ref,
        ),
      );
      final container = ProviderContainer(
        overrides: [
          localDataWorkAdmissionBarrierProvider.overrideWithValue(barrier),
        ],
      );
      addTearDown(container.dispose);
      final orchestrator = container.read(provider);
      final facade = buildHarnessFacade(
        db: db,
        runs: runs,
        sessions: DriftSessionStore(db),
        messages: MessageRepositoryImpl(db),
        conversations: conversations,
        barrier: barrier,
        model: ScriptedModel([]),
        gateway: CountingGateway(),
      );
      final entered = Completer<void>();
      final release = Completer<AgentModelService?>();
      orchestrator.runtimeV2ModelResolver = (_) {
        if (!entered.isCompleted) entered.complete();
        return release.future;
      };
      orchestrator.runtimeV2PrivacyPolicy = runtimePrivacyPolicyFixture;
      orchestrator.runtimeV2PauseResumer = (ticket) async {
        // The prepared record deliberately lacks its session: actual facade
        // startup must propagate failed cleanup instead of returning success.
        runs.refuse = true;
        orchestrator.runtimeV2Register(
          runId: run.id,
          syncId: run.syncId!,
          token: ticket.token,
          completion: Future.value(),
        );
        await facade.resumeParked(ticket);
      };
      await orchestrator.recheckPermissionWaits();
      await entered.future.timeout(const Duration(seconds: 2));
      final entry = registry.byRunId(run.id)!;
      final failed = expectLater(
        entry.completion,
        throwsA(isA<SessionPersistenceException>()),
      );
      release.complete(_ProviderService());
      await failed.timeout(const Duration(seconds: 2));
      expect(registry.byRunId(run.id), same(entry));
      await expectLater(
        barrier.closeAndWait(),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      expect((await runs.getRun(run.id)).status, AgentRunStatus.running);
    },
  );
}
