// SPDX-License-Identifier: MIT
import '../contracts/turn_analytics.dart';
import 'dart:async';
import 'dart:convert';

import '../../browser/browser_run_cleanup.dart';
import '../../trace/agent_trace.dart';
import '../../../../core/async/bounded.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;

import '../../../../core/database/database.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/domain/memory_store/memory_store.dart';
import '../../../../features/agent/domain/runtime/runtime_settings.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/agent/domain/skills/skill_batch_planner.dart';
import '../../../../features/agent/domain/skills/skill_read_models.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../code/code_rpc_bridge.dart';
import '../contracts/model_call.dart';
import '../contracts/run_context_registry.dart';
import '../contracts/session_store.dart';
import '../contracts/tool_surface.dart';
import '../contracts/turn_types.dart';
import '../loop/steering_queue.dart';
import '../prompt/prompt_assembler.dart';
import '../prompt/prompt_inputs_resolver.dart';
import '../tool_schemas/hermes_tool_schemas.dart';
import 'schedule_engine.dart';
import 'scheduled_gateway.dart';
import 'schedule_run_ownership.dart';

/// Runs unattended model turns and script-only jobs through the v2 runtime.
final class RuntimeScheduleFireDelegate implements ScheduleFireDelegate {
  const RuntimeScheduleFireDelegate({
    this.browserCleanup,
    this.traceWriter = const NoopAgentTraceWriter(),
    required this.models,
    required this.modelForJob,
    required this.sessions,
    required this.registry,
    required this.promptInputs,
    required this.assembler,
    required this.contexts,
    required this.gateway,
    required this.loop,
    required this.code,
    required this.skills,
    required this.settings,
  });

  /// Shared trace writer supplied by the schedule provider.
  final AgentTraceWriter traceWriter;
  final BrowserRunCleanup? browserCleanup;
  final AgentModelResolver models;
  final Future<UnifiedModel?> Function(AgentScheduleJob) modelForJob;
  final SessionStore sessions;
  final ToolRegistry registry;
  final PromptInputsResolver promptInputs;
  final PromptAssembler assembler;
  final RuntimeRunContextRegistry contexts;
  final ScheduledCapabilityGateway gateway;
  final TurnLoop loop;
  final CodeRpcBridge code;
  final SkillRepository skills;
  final AgentRuntimeSettings Function() settings;

  Future<RuntimeTurnScope?> _scope(
    AgentScheduleJob job,
    AgentSessionRecord session,
    AgentRun run, {
    required bool scriptOnly,
    required ScheduledRunOwner owner,
  }) async {
    final model = scriptOnly
        ? const UnifiedModel(
            id: 'script',
            name: 'Script',
            provider: ApiProviderType.selfHosted,
          )
        : await owner.read(() => modelForJob(job));
    if (model == null) return null;
    final runtimeSettings = settings();
    final profile = models.profileFor(model);
    final toolsets = scriptOnly || job.enabledToolsetsJson == null
        ? null
        : jsonDecode(job.enabledToolsetsJson!) as List;
    final surface = scriptOnly
        ? ToolSurface.empty
        : await owner.read(
            () => registry.build(
              ToolSurfaceRequest(
                kind: TurnKind.scheduled,
                conversationId: job.conversationId,
                projectId: null,
                model: model,
                modelProfile: profile,
                privateChat: false,
                memoryEnabled: runtimeSettings.memoryEnabled,
                userProfileEnabled: runtimeSettings.userProfileEnabled,
                grantedSshTargets: const [],
                mcpServers: const [],
                connectorAccountsLinked: false,
                platform: defaultTargetPlatform,
                dispatchWhitelist: toolsets == null || toolsets.isEmpty
                    ? null
                    : {
                        for (final name in hermesToolNames)
                          if (toolsets.contains(toolsetOf(name)?.wireName))
                            name,
                      },
              ),
            ),
          );
    owner.requireCurrent();
    final skillSnapshot = await owner.read(() => skills.snapshotForScope());
    final ledger = SkillReadLedger();
    return RuntimeTurnScope(
      analytics: TurnAnalytics(scheduled: true),
      run: run,
      trace: traceWriter.open(
        runId: run.syncId ?? run.id.toString(),
        sessionId: session.sessionUuid,
        conversationId: job.conversationId?.toString(),
      ),
      skillRepository: skillSnapshot,
      session: session,
      kind: TurnKind.scheduled,
      model: model,
      workspace: WorkspaceScopeBinding(conversationId: job.conversationId),
      token: owner.token!,
      surface: surface,
      skillLedger: ledger,
      skillViews: SkillReadSession(ledger),
      memoryApplier: MemoryBatchApplier(),
      trustedUrlFetchHosts: const {},
      attended: false,
      skillActor: SkillActor.foregroundAgent,
      userRequestedSkillEdit: false,
      privateChat: false,
      projectId: null,
      settings: runtimeSettings,
    );
  }

  @override
  Future<ScheduledFireResult> runAgent({
    required AgentScheduleJob job,
    required AgentScheduleOccurrence occurrence,
    required AgentSessionRecord session,
    required AgentRun run,
    required ScheduledRunOwner owner,
    required String prompt,
    required List<String> skills,
    required String continuityPath,
  }) async {
    try {
      final scope = await _scope(
        job,
        session,
        run,
        scriptOnly: false,
        owner: owner,
      );
      if (scope == null ||
          await owner.read(() => models.serviceFor(scope.model)) == null) {
        return const ScheduledFireResult.blocked('model_unavailable');
      }
      contexts.bind(run.id, scope);
      final skillSnapshot = scope.skillRepository!;
      final inputs = await owner.read(
        () => promptInputs.resolve(
          session: session,
          projectId: null,
          model: scope.model,
          surface: scope.surface,
          privateChat: false,
          settings: scope.settings,
          skillSource: skillSnapshot,
        ),
      );
      final frozen = assembler.freeze(
        tiers: assembler.build(inputs),
        surface: scope.surface,
        inputsFingerprint: promptInputs.structuralFingerprint(
          inputs,
          scope.surface,
          privateChat: false,
          settings: scope.settings,
        ),
        modelKey: scope.model.uniqueKey,
        now: DateTime.now(),
      );
      await owner.mutate(() => sessions.freezePrompt(session.id, frozen));
      final bodies = <String>[];
      for (final name in skills) {
        final package = skillSnapshot.getPackage(name);
        if (package == null) {
          return const ScheduledFireResult.blocked('skill_unavailable');
        }
        bodies.add('## Skill: ${package.name}\n${package.body}');
      }
      final instruction = [...bodies, prompt].join('\n\n');
      final request = TurnRequest(
        scope: scope,
        prompt: frozen,
        newInput: [
          SessionMessageDraft(
            role: SessionRole.user,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart(instruction)],
            turnRunId: run.id,
          ),
        ],
        policy: TurnPolicy.scheduled,
        steering: SteeringQueueImpl(),
        cacheDirectives: assembler.cacheDirectives(
          prompt: frozen,
          model: scope.model,
          sessionUuid: session.sessionUuid,
          kind: TurnKind.scheduled,
        ),
      );
      owner.requireCurrent();
      final handle = loop.start(request);
      final outcome = await handle.outcome;
      owner.authority.requireCurrent();
      if (gateway.needsApproval(run.id)) {
        return const ScheduledFireResult.blocked('needs_approval');
      }
      if (outcome.reason == TurnStopReason.completed ||
          outcome.reason == TurnStopReason.iterationCapSummary ||
          outcome.reason == TurnStopReason.timeCapSummary ||
          outcome.reason == TurnStopReason.budgetExhausted) {
        return ScheduledFireResult.completed(outcome.finalText ?? '');
      }
      if (outcome.reason == TurnStopReason.watchdogSettled ||
          outcome.reason == TurnStopReason.timeCapNoSummary) {
        return const ScheduledFireResult.unknown('timed_out');
      }
      if (outcome.reason == TurnStopReason.cancelled ||
          outcome.reason == TurnStopReason.interrupted) {
        return const ScheduledFireResult.unknown('interrupted');
      }
      if (outcome.reason == TurnStopReason.budgetBlocked) {
        return const ScheduledFireResult.blocked('budget_blocked');
      }
      if (outcome.reason == TurnStopReason.consentBlocked) {
        return ScheduledFireResult.blocked(
          outcome.admissionFailure == null
              ? 'consent_blocked'
              : 'privacy_${outcome.admissionFailure!.name}',
          admissionFailure: outcome.admissionFailure,
        );
      }
      if (outcome.reason == TurnStopReason.accountChanged) {
        return const ScheduledFireResult.unknown('identity_changed');
      }
      return const ScheduledFireResult.failed('model_failed');
    } finally {
      unawaited(
        boundedOr<void>(
          traceWriter.close(run.syncId ?? run.id.toString()),
          fallback: null,
          within: const Duration(seconds: 2),
          onFailure: LogEvents.agentRuntimeBookkeepingDegraded,
        ),
      );
      gateway.clear(run.id);
      contexts.unbind(run.id);
      await _closeBrowserSessions(run.id);
    }
  }

  @override
  Future<ScheduledFireResult> runScript({
    required AgentScheduleJob job,
    required AgentScheduleOccurrence occurrence,
    required AgentSessionRecord session,
    required AgentRun run,
    required ScheduledRunOwner owner,
    required String script,
  }) async {
    try {
      final scope = await _scope(
        job,
        session,
        run,
        scriptOnly: true,
        owner: owner,
      );
      if (scope == null) {
        return const ScheduledFireResult.blocked('model_unavailable');
      }
      contexts.bind(run.id, scope);
      final result = await code.run(
        turn: scope,
        executeCodeCallId: 'cron:${job.jobUuid}:${occurrence.id}',
        code: script,
      );
      if (result.timedOut || result.cancelled) {
        return const ScheduledFireResult.unknown('script_outcome_unknown');
      }
      if (result.error != null) {
        return const ScheduledFireResult.failed('script_failed');
      }
      return ScheduledFireResult.completed(result.stdout);
    } finally {
      contexts.unbind(run.id);
      await _closeBrowserSessions(run.id);
    }
  }

  Future<void> _closeBrowserSessions(int runId) async {
    try {
      // Unattended runs have no user continuation that can reclaim a view.
      // The service bounds its join and retains native debt for lazy reclaim.
      await browserCleanup?.closeRunSessionsBounded(
        runId,
        preserveTakeover: false,
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.agentBrowserSessionCleanupTimedOut
            : LogEvents.agentBrowserSessionCleanupDegraded,
        fields: {
          'runRef': LogValue.ref(LogRef.rowId(runId)),
          'failureType': LogValue.errorType(error),
          'stage': LogValue.token('scheduled_turn_end'),
        },
      );
    }
  }
}
