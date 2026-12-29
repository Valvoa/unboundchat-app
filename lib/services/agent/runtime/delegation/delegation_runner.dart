// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/domain/agent_chat_settings.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/agent/domain/agent_private_context.dart';
import '../../../../features/agent/domain/memory_store/memory_store.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/agent/domain/skills/skill_batch_planner.dart';
import '../../../../features/agent/domain/skills/skill_read_models.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../../agent_run_lifecycle.dart';
import '../../browser/browser_run_cleanup.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../contracts/model_call.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/prompt_types.dart';
import '../contracts/run_context_registry.dart';
import '../contracts/session_store.dart';
import '../contracts/tool_surface.dart';
import '../contracts/turn_types.dart';
import '../loop/steering_queue.dart';
import '../prompt/prompt_assembler.dart';
import '../prompt/prompt_inputs_resolver.dart';
import 'delegation_output_schema.dart';
import '../research/research_completion.dart';
import '../research/turn_work_budget.dart';
import '../../trace/agent_trace.dart';
import '../../../../core/async/bounded.dart';

/// How long a parent waits past a child's own limit: the child's setup
/// before its clock starts, plus its final row write.
const _childJoinSlack = Duration(seconds: 5);

/// One self-contained Hermes child request.
class DelegationTask {
  const DelegationTask({
    required this.goal,
    this.context,
    this.outputSchema,
    this.images = const [],
  });
  final String goal;
  final String? context;
  final Map<String, Object?>? outputSchema;
  final List<String> images;

  /// Accepts Hermes' tasks array and the older single-goal call shape.
  static List<DelegationTask> decode(Map<String, Object?> args) {
    final raw = args['tasks'] ?? [args];
    if (raw is! List || raw.isEmpty) {
      final shape = switch (raw) {
        String() => 'a string',
        Map() => 'an object',
        List() => 'an empty array',
        _ => 'a non-array value',
      };
      throw FormatException(
        'tasks must be a non-empty array; received $shape. '
        'Send a JSON array of task objects, not a JSON-encoded string or '
        'a wrapper object. Example: '
        '{"tasks":[{"goal":"Research question"}]}.',
      );
    }
    return raw
        .asMap()
        .entries
        .map((entry) {
          final index = entry.key;
          final item = entry.value;
          if (item is! Map) {
            throw FormatException('tasks[$index] must be an object');
          }
          final task = item.cast<String, Object?>();
          final goal = task['goal'];
          if (goal is! String || goal.trim().isEmpty) {
            throw FormatException(
              'tasks[$index].goal must be a non-empty string. '
              'Use goal, not task or prompt, for the child instructions.',
            );
          }
          final context = task['context'];
          if (context != null && context is! String) {
            throw FormatException('tasks[$index].context must be text');
          }
          final schema = task['output_schema'];
          if (schema != null && schema is! Map) {
            throw FormatException(
              'tasks[$index].output_schema must be an object',
            );
          }
          final images = task['images'];
          if (images != null &&
              (images is! List ||
                  images.length > 8 ||
                  images.any((e) => e is! String))) {
            throw const FormatException(
              'images must be at most eight paths or URLs',
            );
          }
          if (images is List) {
            for (final image in images.cast<String>()) {
              final path = WorkspacePath.tryParse(image);
              final url = Uri.tryParse(image);
              final workspaceImage =
                  image.startsWith('/') &&
                  path != null &&
                  path.mount != WorkspaceMount.home;
              final publicImage =
                  url != null &&
                  {'http', 'https'}.contains(url.scheme) &&
                  url.host.isNotEmpty &&
                  url.userInfo.isEmpty;
              if (!workspaceImage && !publicImage) {
                throw const FormatException(
                  'images must use workspace paths or public URLs',
                );
              }
            }
          }
          return DelegationTask(
            goal: goal,
            context: context as String?,
            outputSchema: schema == null
                ? null
                : (schema as Map).cast<String, Object?>(),
            images: images == null ? const [] : (images as List).cast<String>(),
          );
        })
        .toList(growable: false);
  }
}

/// A child self-report, kept separate from confirmed parent effects.
class DelegationChildResult {
  const DelegationChildResult({
    required this.index,
    required this.status,
    required this.summary,
    this.schemaValid,
    this.schemaErrors,
    required this.iterations,
    required this.childRunSyncId,
  });
  final int index;
  final String status;
  final String summary;
  final bool? schemaValid;
  final List<String>? schemaErrors;
  final int iterations;
  final String childRunSyncId;

  Map<String, Object?> toJson() => {
    'task_index': index,
    'status': status,
    'summary': summary,
    'api_calls': iterations,
    'child_run_sync_id': childRunSyncId,
    if (status == 'timed_out') 'unknown_effect': true,
    if (schemaValid != null) 'schema_valid': schemaValid,
    if (schemaErrors != null && schemaErrors!.isNotEmpty)
      'schema_errors': schemaErrors,
  };
}

/// Runs children within a parent tool call and joins their summaries.
abstract interface class DelegationRunner {
  Future<List<DelegationChildResult>> run({
    required RuntimeTurnScope parent,
    required String delegateCallId,
    required List<DelegationTask> tasks,
  });
}

/// Runs at most three children at once and returns them in request order.
Future<List<T>> runDelegationQueue<T>({
  required int count,
  required Future<T> Function(int index) child,
  required bool Function() cancelled,
  required T Function(int index) cancelledResult,
}) async {
  final results = List<T?>.filled(count, null);
  var next = 0;
  Future<void> worker() async {
    while (next < count && !cancelled()) {
      final index = next++;
      results[index] = await child(index);
    }
  }

  await Future.wait([for (var i = 0; i < count && i < 3; i++) worker()]);
  for (var i = 0; i < count; i++) {
    results[i] ??= cancelledResult(i);
  }
  return results.cast<T>();
}

/// Propagates a parent stop to a child already running or created later.
void linkDelegationCancellation(
  AgentRunCancellationToken parent,
  AgentRunCancellationToken child,
) {
  unawaited(parent.cancelled.then((_) => child.cancel()));
  if (parent.isCancelled) child.cancel();
}

/// Creates isolated child sessions while retaining the parent's authority.
class RuntimeDelegationRunner implements DelegationRunner {
  RuntimeDelegationRunner({
    required this.sessions,
    required this.runs,
    required this.registry,
    required this.contexts,
    required this.loop,
    required this.models,
    required this.inputs,
    required this.assembler,
    required this.gateway,
    this.browserCleanup,
    this.traceWriter = const NoopAgentTraceWriter(),
  });

  /// Shared run trace writer supplied by the runtime provider.
  final AgentTraceWriter traceWriter;
  final SessionStore sessions;
  final AgentRunRepository runs;
  final ToolRegistry registry;
  final RuntimeRunContextRegistry contexts;
  final TurnLoop loop;
  final AgentModelResolver models;
  final PromptInputsResolver inputs;
  final PromptAssembler assembler;
  final RuntimeCapabilityGateway gateway;

  /// Browserless harnesses may omit this; product graphs share the facade owner.
  final BrowserRunCleanup? browserCleanup;

  @override
  Future<List<DelegationChildResult>> run({
    required RuntimeTurnScope parent,
    required String delegateCallId,
    required List<DelegationTask> tasks,
  }) async {
    if (parent.kind == TurnKind.child) {
      throw StateError('nested delegation is blocked');
    }
    if (tasks.isEmpty) return const [];
    parent.token.requirePrivacyCurrent();
    final parentBudget = TurnWorkBudget.forTurn(parent);
    if (parentBudget != null &&
        (parentBudget.exhausted ||
            parentBudget.summarizing ||
            parentBudget.fenced)) {
      return [
        for (var index = 0; index < tasks.length; index++)
          DelegationChildResult(
            index: index,
            status: 'refused',
            summary: researchLocalizations().agentRuntimeTimeCapNoSummary,
            iterations: 0,
            childRunSyncId: '',
          ),
      ];
    }
    if (!parent.token.reserveDelegatedChildren(tasks.length)) {
      final remaining =
          AgentRunCancellationToken.maxDelegatedChildren -
          parent.token.delegatedChildrenAdmitted;
      final refused = [
        for (var i = 0; i < tasks.length; i++)
          DelegationChildResult(
            index: i,
            status: 'refused',
            summary:
                'Refused ${tasks.length} requested children; '
                '$remaining of the 50-child turn allowance remain.',
            iterations: 0,
            childRunSyncId: '',
          ),
      ];
      final research = ResearchCompletion.forTurn(parent);
      for (final result in refused) {
        research?.recordChild(
          tasks[result.index].goal,
          result.status,
          result.summary,
        );
      }
      return refused;
    }
    final results = await runDelegationQueue(
      count: tasks.length,
      child: (index) =>
          _runResearchChild(parent, delegateCallId, index, tasks[index]),
      cancelled: () =>
          parent.token.isCancelled ||
          parentBudget?.exhausted == true ||
          parentBudget?.summarizing == true,
      cancelledResult: (index) => DelegationChildResult(
        index: index,
        status: 'cancelled',
        summary: '',
        iterations: 0,
        childRunSyncId: '',
      ),
    );
    final research = ResearchCompletion.forTurn(parent);
    for (final result in results) {
      research?.recordChild(
        tasks[result.index].goal,
        result.status,
        result.summary,
      );
    }
    return results;
  }

  Future<DelegationChildResult> _runResearchChild(
    RuntimeTurnScope parent,
    String callId,
    int index,
    DelegationTask task,
  ) async {
    final research = ResearchCompletion.forTurn(parent);
    if (research == null) return _runBudgetedChild(parent, callId, index, task);
    DelegationChildResult result;
    if (!research.admitChild(task.goal)) {
      result = DelegationChildResult(
        index: index,
        status: 'refused',
        summary: researchLocalizations().agentRuntimeTurnPartiallyFailed,
        iterations: 0,
        childRunSyncId: '',
      );
    } else {
      var active = true;
      var cleanupClaimed = false;
      AgentRun? created;
      void Function()? stop;
      try {
        result = await research.operation(
          parent,
          (scope) => _runOne(
            scope,
            callId,
            index,
            task,
            stillActive: () => active,
            // A close timeout must not consume the child's work deadline.
            closeBrowserOnReturn: false,
            onCreated: (run, cancel) {
              created = run;
              stop = cancel;
            },
          ),
          // The child's closing answer fits inside its own limit; the slack
          // covers setup before its clock starts and its final row write.
          within: research.limits.childWork + _childJoinSlack,
        );
        // log-hygiene: ignore bounded logs expiry; report shows unknown
      } on TimeoutException {
        active = false;
        stop?.call();
        parent.trace.record(
          AgentTraceKind.childRun,
          status: AgentTraceStatus.timeout,
          data: {
            'childRunId': created?.syncId,
            'phase': 'end',
            'stopReason': 'timeCapNoSummary',
            'unknownEffect': true,
          },
        );
        if (created case final run?) {
          cleanupClaimed = true;
          // The bounded operation can return while the old loop still waits.
          await _closeChildBrowserSessions(run.id);
          await runs.updateRun(
            id: run.id,
            status: AgentRunStatus.failed,
            errorMessage: researchLocalizations().hermesProblemTimedOut,
            markCompletedAt: true,
          );
        }
        result = DelegationChildResult(
          index: index,
          status: 'timed_out',
          summary: researchLocalizations().hermesProblemTimedOut,
          iterations: 0,
          childRunSyncId: created?.syncId ?? '',
        );
      } finally {
        active = false;
        final endedRun = created;
        if (!cleanupClaimed && endedRun != null) {
          await _closeChildBrowserSessions(endedRun.id);
        }
      }
    }
    research.recordChild(
      task.goal,
      result.schemaValid == false ? 'failed' : result.status,
      result.summary,
    );
    return result;
  }

  Future<DelegationChildResult> _runBudgetedChild(
    RuntimeTurnScope parent,
    String callId,
    int index,
    DelegationTask task,
  ) async {
    final budget = TurnWorkBudget.forTurn(parent);
    var active = true;
    AgentRun? created;
    void Function()? stop;
    // The child's closing answer fits inside its own limit. The parent's
    // remaining work ends at its fence, so a join never eats its reserve.
    final childLimit = TurnPolicy.child.activeWorkBudget + _childJoinSlack;
    final within = budget != null && budget.remaining < childLimit
        ? budget.remaining
        : childLimit;
    try {
      final work = _runOne(
        parent,
        callId,
        index,
        task,
        stillActive: () => active,
        closeBrowserOnReturn: false,
        onCreated: (run, cancel) {
          created = run;
          stop = cancel;
        },
      );
      return budget != null
          ? await budget.boundActive(work, within)
          : await bounded(
              work,
              within: within,
              onTimeout: LogEvents.agentOrchestratorRunDegraded,
            );
      // log-hygiene: ignore timed_out and unknown effects are returned to the parent below
    } on TimeoutException {
      active = false;
      stop?.call();
      if (created case final run?) {
        unawaited(
          boundedOr<void>(
            runs
                .markRunTerminalIfActive(
                  id: run.id,
                  status: AgentRunStatus.failed,
                  metadataPatch: {
                    'statusReason': 'budgetExhausted',
                    'unknownEffect': true,
                  },
                  errorMessage: researchLocalizations().hermesProblemTimedOut,
                )
                .then((_) {}),
            fallback: null,
            within: const Duration(seconds: 2),
            onFailure: LogEvents.agentRuntimeBookkeepingDegraded,
          ),
        );
      }
      parent.trace.record(
        AgentTraceKind.childRun,
        status: AgentTraceStatus.timeout,
        data: {
          'childRunId': created?.syncId,
          'phase': 'end',
          'stopReason': 'budgetExhausted',
          'unknownEffect': true,
        },
      );
      return DelegationChildResult(
        index: index,
        status: 'timed_out',
        summary: researchLocalizations().hermesProblemTimedOut,
        iterations: 0,
        childRunSyncId: created?.syncId ?? '',
      );
    } finally {
      active = false;
      if (created case final run?) {
        await boundedOr<void>(
          _closeChildBrowserSessions(run.id),
          fallback: null,
          within: const Duration(seconds: 2),
          onFailure: LogEvents.agentRuntimeBookkeepingDegraded,
        );
      }
    }
  }

  Future<DelegationChildResult> _runOne(
    RuntimeTurnScope parent,
    String delegateCallId,
    int index,
    DelegationTask task, {
    bool Function()? stillActive,
    bool closeBrowserOnReturn = true,
    void Function(AgentRun run, void Function() cancel)? onCreated,
  }) async {
    AgentRun? run;
    AgentRunCancellationToken? token;
    TurnWorkBudget? workBudget;
    var terminalReason = TurnStopReason.modelFailed;
    AgentRunTrace? childTrace;
    parent.token.requirePrivacyCurrent();
    final completion = Completer<void>();
    var iterations = 0;
    try {
      if (parent.token.isCancelled) {
        return DelegationChildResult(
          index: index,
          status: 'cancelled',
          summary: '',
          iterations: 0,
          childRunSyncId: '',
        );
      }
      final parentMetadata = runs.decodeMetadata(parent.run.metadata);
      final metadata = <String, dynamic>{
        'agentRuntimeVersion': 2,
        'privateChat': parent.privateChat,
        'modelProvider': parent.model.provider.name,
        'modelId': parent.model.id,
        'modelSupportsTools': parent.surface.tools.isNotEmpty,
        'modelSupportsVision': parent.model.supportsVision,
        'modelSupportsZdr': parent.model.supportsZdr,
        'zdrEnabled': parent.token.zdrEnabled,
        'delegationCallId': delegateCallId,
        for (final key in [
          agentPermissionsMetadataKey,
          agentChatSettingsMetadataKey,
          agentPrivateContextMetadataKey,
          'attachedProjectId',
        ])
          if (parentMetadata.containsKey(key)) key: parentMetadata[key],
      };
      run = await runs.createRun(
        query: 'Delegated task (${utf8.encode(task.goal).length} bytes)',
        title: 'Delegated task',
        parentRunId: parent.run.id,
        conversationId: parent.session.conversationId,
        runType: 'agent_v2_child',
        metadata: metadata,
      );
      parent.trace.record(
        AgentTraceKind.childRun,
        data: {'childRunId': run.syncId, 'phase': 'start'},
      );
      onCreated?.call(run, () {
        token?.cancel();
        workBudget?.end(TurnStopReason.budgetExhausted, steps: iterations);
        // Cancellation fences admission; the registered completion still owns
        // provider usage and cleanup until _runOne actually settles.
      });
      if (stillActive?.call() == false) {
        throw const AgentRunCancelledException();
      }
      final session = await sessions.createSession(
        kind: AgentSessionKind.child,
        conversationId: parent.session.conversationId,
        parentSessionId: parent.session.id,
        parentRunId: parent.run.id,
      );
      run = await runs.updateMetadata(
        id: run.id,
        update: (current) => {...current, 'sessionUuid': session.sessionUuid},
      );
      final profile = models.profileFor(parent.model);
      final surface = await registry.build(
        ToolSurfaceRequest(
          kind: TurnKind.child,
          conversationId: parent.session.conversationId,
          projectId: parent.projectId,
          model: parent.model,
          modelProfile: profile,
          privateChat: parent.privateChat,
          memoryEnabled: false,
          userProfileEnabled: false,
          grantedSshTargets: const [],
          mcpServers: const [],
          connectorAccountsLinked: false,
          platform: defaultTargetPlatform,
          parentManifest: parent.surface.toManifest(),
        ),
      );
      final blocked = {
        'delegate_task',
        'clarify',
        'memory',
        'send_notification',
        'reminder',
        'tasks',
        'cronjob',
        'cronjob_manage',
      };
      if (surface.modelVisibleToolNames.any(blocked.contains)) {
        throw StateError('child surface contains a blocked tool');
      }
      final resolved = await inputs.resolve(
        session: session,
        projectId: parent.projectId,
        model: parent.model,
        surface: surface,
        privateChat: true,
        settings: parent.settings,
      );
      if (stillActive?.call() == false) {
        throw const AgentRunCancelledException();
      }
      final context = task.context?.trim() ?? '';
      final contract = task.outputSchema == null
          ? ''
          : '\n\nOUTPUT CONTRACT (machine-validated):\n'
                'Your FINAL response must be ONLY the JSON value that validates against this JSON Schema — no prose before or after it, no code fence, no explanation. Anything else costs a correction turn and, if it fails again, is handed to the caller unvalidated.\n${jsonEncode(task.outputSchema)}';
      final childInputs = PromptBuildInputs(
        model: resolved.model,
        toolNames: resolved.toolNames,
        identity:
            'You are a focused subagent working on a specific delegated task.'
            '${context.isEmpty ? '' : '\n\nCONTEXT:\n$context'}$contract\n\n'
            'Complete this task using the tools available to you. When finished, provide a clear, concise summary of:\n'
            '- What you did\n- What you found or accomplished\n- Any files you created or modified\n- Any issues encountered\n\n'
            'Keep your final summary tight: lead with outcomes, prefer bullet points over paragraphs.',
        personalityName: resolved.personalityName,
        personalityContent: resolved.personalityContent,
        projectAgentsMd: resolved.projectAgentsMd,
        skillsIndex: resolved.skillsIndex,
        memory: null,
        env: resolved.env,
        now: resolved.now,
      );
      final prompt = assembler.freeze(
        tiers: assembler.build(childInputs),
        surface: surface,
        inputsFingerprint: 'child:${parent.session.sessionUuid}',
        modelKey: parent.model.uniqueKey,
        now: DateTime.now(),
      );
      await sessions.freezePrompt(session.id, prompt);
      token = AgentRunCancellationToken(
        runId: run.id,
        syncId: run.syncId ?? '',
        initialMaxToolIterations: 50,
        privacyPolicy: parent.token.privacyPolicy,
        localDataIdentity: parent.token.localDataIdentity,
        transferOperation: parent.token.transferOperation,
        admissionBarrier: parent.token.admissionBarrier,
        accountWriteAllowed: parent.token.accountWriteAllowed,
      );
      final childToken = token;
      final research = ResearchCompletion.forTurn(parent);
      research?.bindChild(childToken, goal: task.goal);
      final childResearch = ResearchCompletion.forToken(childToken);
      linkDelegationCancellation(parent.token, childToken);
      TurnWorkBudget.forTurn(parent)?.bindChild(childToken);
      final ledger = SkillReadLedger();
      childTrace = traceWriter.open(
        runId: run.syncId ?? run.id.toString(),
        sessionId: session.sessionUuid,
        conversationId: parent.session.conversationId?.toString(),
        parentRunId: parent.trace.runId.isEmpty
            ? parent.run.syncId ?? parent.run.id.toString()
            : parent.trace.runId,
      );
      final scope = RuntimeTurnScope(
        run: run,
        trace: childTrace,
        analytics: parent.analytics,
        session: session,
        kind: TurnKind.child,
        model: parent.model,
        workspace: WorkspaceScopeBinding(
          conversationId: parent.workspace.conversationId,
          projectId: parent.workspace.projectId,
        ),
        token: childToken,
        surface: surface,
        skillLedger: ledger,
        skillViews: SkillReadSession(ledger),
        memoryApplier: MemoryBatchApplier(),
        trustedUrlFetchHosts: parent.trustedUrlFetchHosts,
        attended: false,
        skillActor: SkillActor.foregroundAgent,
        userRequestedSkillEdit: false,
        privateChat: parent.privateChat,
        projectId: parent.projectId,
        settings: parent.settings,
      );
      workBudget = TurnWorkBudget.begin(scope, TurnPolicy.child, runs: runs)
        ..facadeOwned = true;
      contexts.bind(run.id, scope);
      await gateway.registerTurn(scope, completion.future);
      await runs.updateRun(id: run.id, status: AgentRunStatus.running);
      final previouslySharedImages = <String, SessionImagePart>{};
      if (parent.model.supportsVision && task.images.isNotEmpty) {
        final parentMessages = await sessions.activeMessages(parent.session.id);
        for (final message in parentMessages) {
          if (message.role != SessionRole.user) continue;
          for (final part in message.content) {
            if (part is SessionImagePart) {
              previouslySharedImages[part.file.path.display] = part;
            }
          }
        }
      }
      final imageParts = <SessionImagePart>[
        for (final image in task.images) ?previouslySharedImages[image],
      ];
      final input = SessionMessageDraft(
        role: SessionRole.user,
        kind: SessionMessageKind.normal,
        content: [
          SessionTextPart(
            _goalText(
              task,
              attached: imageParts
                  .map((part) => part.file.path.display)
                  .toSet(),
              canInspect: surface.resolve('vision_analyze') != null,
            ),
          ),
          ...imageParts,
        ],
        turnRunId: run.id,
      );
      final first = await loop
          .start(
            TurnRequest(
              scope: scope,
              prompt: prompt,
              newInput: [input],
              policy: TurnPolicy.child,
              steering: SteeringQueueImpl(),
              cacheDirectives: assembler.cacheDirectives(
                prompt: prompt,
                model: parent.model,
                sessionUuid: session.sessionUuid,
                kind: TurnKind.child,
              ),
            ),
          )
          .outcome;
      iterations = first.iterationsUsed;
      var summary = first.finalText ?? '';
      var reason = first.reason;
      terminalReason = reason;
      bool? schemaValid;
      List<String>? schemaErrors;
      if (task.outputSchema case final schema?) {
        schemaErrors = validateDelegationOutput(summary, schema);
        schemaValid = schemaErrors.isEmpty;
        if (!schemaValid &&
            summary.trim().isNotEmpty &&
            !childToken.isCancelled &&
            reason == TurnStopReason.completed) {
          final correction = SessionMessageDraft(
            role: SessionRole.user,
            kind: SessionMessageKind.normal,
            content: [SessionTextPart(buildDelegationCorrection(schemaErrors))],
            turnRunId: run.id,
          );
          final retried = await loop
              .start(
                TurnRequest(
                  scope: scope,
                  prompt: prompt,
                  newInput: [correction],
                  policy: const TurnPolicy(
                    maxIterations: 1,
                    graceCallAtCap: false,
                  ),
                  steering: SteeringQueueImpl(),
                ),
              )
              .outcome;
          if (retried.reason == TurnStopReason.cancelled ||
              retried.reason == TurnStopReason.accountChanged) {
            reason = retried.reason;
          }
          iterations += retried.iterationsUsed;
          if (retried.finalText?.trim().isNotEmpty == true) {
            summary = retried.finalText!;
          }
          schemaErrors = validateDelegationOutput(summary, schema);
          schemaValid = schemaErrors.isEmpty;
        }
      }
      terminalReason = reason;
      final status = childResearch?.timedOut == true
          ? 'timed_out'
          : switch (reason) {
              TurnStopReason.completed => 'completed',
              TurnStopReason.budgetExhausted ||
              TurnStopReason.watchdogSettled ||
              TurnStopReason.timeCapSummary ||
              TurnStopReason.timeCapNoSummary => 'timed_out',
              TurnStopReason.iterationCapSummary ||
              TurnStopReason.iterationCapNoSummary => 'iteration_cap',
              TurnStopReason.cancelled ||
              TurnStopReason.accountChanged => 'cancelled',
              _ => 'failed',
            };
      if (stillActive?.call() == false) {
        throw const AgentRunCancelledException();
      }
      await runs.updateRun(
        id: run.id,
        status: status == 'completed' || status == 'iteration_cap'
            ? AgentRunStatus.completed
            : status == 'cancelled'
            ? AgentRunStatus.cancelled
            : AgentRunStatus.failed,
        resultMarkdown: summary,
        errorMessage: status == 'timed_out'
            ? researchLocalizations().hermesProblemTimedOut
            : null,
        markCompletedAt: true,
      );
      parent.trace.record(
        AgentTraceKind.childRun,
        data: {
          'childRunId': run.syncId,
          'phase': 'end',
          'stopReason': reason.name,
        },
      );
      return DelegationChildResult(
        index: index,
        status: status,
        summary: summary,
        schemaValid: schemaValid,
        schemaErrors: schemaErrors,
        iterations: iterations,
        childRunSyncId: run.syncId ?? '',
      );
    } on Object catch (error) {
      terminalReason = token?.isCancelled == true
          ? TurnStopReason.cancelled
          : TurnStopReason.modelFailed;
      if (run != null && stillActive?.call() != false) {
        parent.trace.record(
          AgentTraceKind.childRun,
          status: AgentTraceStatus.error,
          data: {
            'childRunId': run.syncId,
            'phase': 'end',
            'stopReason': terminalReason.name,
          },
        );
      }
      if (stillActive?.call() != false) {
        AppLogger.instance.event(
          LogEvents.agentRuntimeDelegationChildFailed,
          fields: {'taskIndex': LogValue.count(index)},
          error: error,
        );
      }
      if (run != null && stillActive?.call() != false) {
        await runs.updateRun(
          id: run.id,
          status: AgentRunStatus.failed,
          errorMessage: 'Delegated child failed.',
          markCompletedAt: true,
        );
      }
      return DelegationChildResult(
        index: index,
        status: 'failed',
        summary: '',
        iterations: iterations,
        childRunSyncId: run?.syncId ?? '',
      );
    } finally {
      workBudget?.end(terminalReason, steps: iterations);
      if (childTrace != null) {
        final close = traceWriter
            .close(childTrace.runId)
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stack) {
                AppLogger.instance.event(
                  LogEvents.agentRuntimeBookkeepingDegraded,
                  fields: {
                    ...failureReasonFields(
                      error,
                      fallbackCode: AppErrorCode.agentSessionPersistFailed,
                    ),
                    'phase': LogValue.token('child_trace_cleanup'),
                  },
                  error: error,
                  stackTrace: stack,
                );
              },
            );
        await boundedOr<void>(
          close,
          fallback: null,
          within: const Duration(seconds: 2),
          onFailure: LogEvents.agentRuntimeBookkeepingDegraded,
        );
        // A bounded observation cannot release an outstanding SQL flush.
        await close;
      }
      if (run != null) contexts.unbind(run.id);
      token?.cancel();
      final cleanup = run == null
          ? Future<void>.value()
          : _closeChildBrowserSessions(run.id);
      // The wrapper owns the bounded parent result. Browser settlement may
      // outlive that result, but never the registered lifecycle completion.
      if (closeBrowserOnReturn) await cleanup;
      unawaited(cleanup.then<void>((_) => completion.complete()));
    }
  }

  Future<void> _closeChildBrowserSessions(int runId) async {
    try {
      // A returned child has no continuation that could take back its view.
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
          'stage': LogValue.token('child_turn_end'),
        },
      );
    }
  }

  String _goalText(
    DelegationTask task, {
    required Set<String> attached,
    required bool canInspect,
  }) {
    final pending = task.images.where((image) => !attached.contains(image));
    if (pending.isEmpty) return task.goal;
    final hints = task.images
        .where((image) => !attached.contains(image))
        .map((image) => '[Image reference: $image]');
    return '${task.goal}\n\n${hints.join('\n')}'
        '${canInspect ? '\nUse vision_analyze to inspect these images.' : ''}';
  }
}
