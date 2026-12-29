// SPDX-License-Identifier: MIT
import '../../../../../helpers/runtime_privacy_fixture.dart';
import 'dart:async';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:drift/drift.dart' show Value;

import 'package:unboundchat/services/agent/browser/browser_run_cleanup.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show AgentRunStatus;
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_run_ownership.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_job_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/bridge/orchestrator_runtime_gateway.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_inputs_resolver.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_engine.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_runtime_fire.dart';
import 'package:unboundchat/services/agent/runtime/schedule/scheduled_gateway.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

import '../../../../../helpers/test_database.dart';
import '../facade/runtime_facade_harness.dart';

part 'schedule_toolset_regression_fixtures.dart';
part 'schedule_owned_lifecycle_fixtures.dart';
part 'schedule_provider_join_fixtures.dart';
part 'schedule_browser_cleanup_fixtures.dart';

class _Files extends Fake implements WorkspaceFileStore {}

class _Code extends Fake implements CodeRpcBridge {}

class _Models extends Fake implements AgentModelResolver {
  _Models(this.service, {this.toolsEnabled = false});
  final bool toolsEnabled;
  final ScriptedModel service;
  @override
  Future<AgentModelService?> serviceFor(UnifiedModel model) async => service;
  @override
  Future<UnifiedModel?> fallbackFor(UnifiedModel model) async => null;
  @override
  ModelCapabilityProfile profileFor(UnifiedModel model) =>
      ModelCapabilityProfile(
        supportsTools: toolsEnabled,
        supportsServerWebSearch: false,
        supportsVision: false,
        replayKind: ProviderReplayKind.none,
        contextLength: 32768,
        cacheRoute: PromptCacheRoute.none,
      );
}

class _Inputs extends Fake implements PromptInputsResolver {
  @override
  Future<PromptBuildInputs> resolve({
    required AgentSessionRecord session,
    required int? projectId,
    required UnifiedModel model,
    required ToolSurface surface,
    required bool privateChat,
    required AgentRuntimeSettings settings,
    SkillIndexSource? skillSource,
  }) async => PromptBuildInputs(
    model: model,
    toolNames: const {},
    identity: 'Synthetic identity',
    skillsIndex: const {},
    env: const RuntimeEnvironmentFacts(
      platform: 'test',
      osVersion: 'test',
      appVersion: 'test',
      locale: 'en',
      timeZoneName: 'UTC',
      sshTargetLabels: [],
      permissionModeName: 'ask_every_time',
      mounts: ['/home'],
    ),
    now: DateTime.utc(2026),
  );
  @override
  String structuralFingerprint(
    PromptBuildInputs inputs,
    ToolSurface surface, {
    required bool privateChat,
    required AgentRuntimeSettings settings,
  }) => 'synthetic-inputs';
}

void main() {
  _registerScheduleOwnedLifecycleTests();
  _registerToolsetRegressions();
  test(
    'production scheduled loop dispatches paid provider through identity admission',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final sessions = DriftSessionStore(db);
      final jobs = AgentScheduleJobRepository(db);
      final now = DateTime.utc(2026, 10);
      final job = await jobs.create(
        prompt: 'Scheduled question',
        scheduleExpr: 'every 1h',
        scheduleKind: 'interval',
        timeZone: 'UTC',
        nextDueAt: now,
        conversationId: null,
      );
      final claim = await jobs.claim(
        job: job,
        dueAt: now,
        nextDueAt: now.add(const Duration(hours: 1)),
        trigger: 'manualRun',
        now: now,
      );
      final session = await sessions.createSession(
        kind: AgentSessionKind.scheduled,
        scheduleJobId: job.id,
      );
      final run = await runs.createRun(
        query: 'Synthetic question',
        title: 'Scheduled',
        runType: 'agent_v2_scheduled',
      );
      final provider = ScriptedModel([textReply('Scheduled answer')]);
      final models = _Models(provider);
      var admissions = 0;
      var dispatched = 0;
      final orchestrator = AgentOrchestratorService(
        runRepository: runs,
        budgetAdmissionReader: ({required model, required identity}) async {
          expect(identity, db.localDataIdentity);
          admissions++;
          return GenerationAdmissionReservation(
            identity: identity,
            reservationId: 'synthetic-hold',
            release: () {},
            dispatch: () async {
              dispatched++;
            },
          );
        },
      );
      final gateway = ScheduledCapabilityGateway(
        OrchestratorRuntimeGateway(
          orchestrator: orchestrator,
          models: models,
          kernel: AgentCapabilityKernel(
            [],
            runRepository: runs,
            permissionService: AgentPermissionService(runs),
          ),
        ),
      );
      final files = _Files();
      final registry = RuntimeToolRegistry(
        schemas: const HermesToolSchemaCatalog(),
        families: [],
      );
      const texts = HermesPromptTextsAdapter();
      final scheduled = createScheduledTurnLoop(
        sessions: sessions,
        registry: registry,
        files: files,
        models: models,
        gateway: gateway,
        texts: texts,
      );
      final delegate = RuntimeScheduleFireDelegate(
        browserCleanup: _BrowserCleanup(),
        models: models,
        modelForJob: (_) async => harnessModel,
        sessions: sessions,
        registry: registry,
        promptInputs: _Inputs(),
        assembler: const PromptAssembler(texts),
        contexts: InMemoryRuntimeRunContextRegistry(),
        gateway: gateway,
        loop: scheduled.loop,
        code: _Code(),
        skills: DriftSkillRepository(db),
        settings: () => const AgentRuntimeSettings(),
      );
      final owner = ScheduledRunOwner(
        ScheduleRunAuthority(
          privacyPolicy: runtimePrivacyPolicyFixture,
          identity: db.localDataIdentity,
          barrier: LocalDataWorkAdmissionBarrier(db.localDataIdentity),
          generation: 0,
          beginTransfer: () => null,
        ),
      );
      owner.policy = await owner.read(
        () => owner.authority.privacyPolicy(db.localDataIdentity),
      );
      final token = owner.bind(run, scriptOnly: false);
      orchestrator.runtimeV2Register(
        runId: run.id,
        syncId: run.syncId!,
        token: token,
        completion: owner.completion,
      );
      final result = await delegate.runAgent(
        job: job,
        occurrence: claim!.occurrence,
        session: session,
        run: run,
        owner: owner,
        prompt: job.prompt,
        skills: [],
        continuityPath: '/home/cron/',
      );
      await owner.settle();
      expect(result.status, CronOccurrenceStatus.completed);
      expect(provider.seen, hasLength(1));
      expect(admissions, 1);
      expect(dispatched, 1);
    },
  );
}
