// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../../core/database/database.dart' show AgentRun;
import '../../../../core/database/tables.dart' show AgentRunStatus;
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/data/repositories/agent_learning_job_repository.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/agent/domain/skills/skill_batch_planner.dart';
import '../../../../features/agent/domain/skills/skill_read_models.dart';
import '../../../../features/agent/domain/runtime/runtime_settings.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/settings/data/providers/budget_provider.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../../../api/streaming_chunk.dart';
import '../../../background/background_streaming_service.dart';
import '../../../cost/cost_reservation_ledger.dart';
import '../../../privacy/ai_transfer_consent.dart';
import '../../../privacy/privacy_settings_provider.dart';
import '../../../privacy/ai_transfer_client_admission.dart'
    show AiTransferAdmissionException, AiTransferAdmissionFailure;
import '../../agent_run_lifecycle.dart';
import '../../trace/agent_trace.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/prompt_types.dart';
import '../contracts/run_context_registry.dart';
import '../contracts/session_store.dart';
import '../contracts/tool_surface.dart';
import '../contracts/turn_types.dart';
import '../contracts/turn_analytics.dart';
import '../loop/steering_queue.dart';
import '../prompt/prompt_assembler.dart';
import 'review_policy.dart';
import 'review_receipts.dart';

/// The fork's actual terminal cleanup did not settle successfully. A failed
/// job receipt cannot release the owner of its native lease or running row.
final class LearningForkCleanupFailure implements Exception {
  LearningForkCleanupFailure(this.cause);

  final Object cause;

  @override
  String toString() => 'Learning fork terminal cleanup did not complete';
}

/// Identity, consent and background-lease authority a fork runs under.
///
/// A post-turn review inherits the finished turn's; a retried or curator job
/// gets the current one from the app.
class LearningRunAuthority {
  const LearningRunAuthority({
    this.identity,
    this.barrier,
    this.transferOperation,
    this.acquireBackgroundLease,
    this.privacyPolicy,
  });

  factory LearningRunAuthority.fromToken(
    AgentRunCancellationToken token, {
    LearningLeaseAcquirer? acquireBackgroundLease,
  }) => LearningRunAuthority(
    identity: token.localDataIdentity,
    barrier: token.admissionBarrier,
    transferOperation: token.transferOperation,
    acquireBackgroundLease: acquireBackgroundLease,
    privacyPolicy: token.privacyPolicy,
  );

  final LocalDataIdentity? identity;
  final LocalDataWorkAdmissionBarrier? barrier;
  final AiTransferConsentOperation? transferOperation;
  final LearningLeaseAcquirer? acquireBackgroundLease;
  final PrivacyPolicyRequest? privacyPolicy;
}

typedef LearningLeaseAcquirer =
    Future<BackgroundStreamingLease?> Function(
      String runSyncId,
      String modelName,
      int? conversationId,
    );

/// Builds a turn loop whose model calls go through [gateway]; the fork wraps
/// the real gateway to enforce Hermes' aggregate input-token budget.
typedef LearningLoopFactory =
    TurnLoop Function(RuntimeCapabilityGateway gateway);

/// Everything one fork needs. A review replays [prefix] under the parent's
/// exact [prompt]; a curator pass has an empty prefix and its own prompt.
class LearningForkSpec {
  const LearningForkSpec({
    required this.jobUuid,
    required this.kind,
    required this.runType,
    required this.title,
    required this.policy,
    required this.skillActor,
    required this.attended,
    required this.prompt,
    required this.prefix,
    required this.userMessage,
    required this.whitelist,
    required this.model,
    required this.settings,
    required this.authority,
    required this.cacheSessionUuid,
    this.learningJobId,
    this.conversationId,
    this.parentSessionId,
    this.parentRunId,
    this.projectId,
    this.inputTokenBudget,
  });

  final String jobUuid;
  final TurnKind kind;
  final String runType;
  final String title;
  final TurnPolicy policy;
  final SkillActor skillActor;
  final bool attended;
  final FrozenPrompt prompt;
  final List<SessionMessage> prefix;
  final String userMessage;
  final Set<String> whitelist;
  final UnifiedModel model;
  final AgentRuntimeSettings settings;
  final LearningRunAuthority authority;

  /// The parent session's uuid, so Codex keys the fork into the parent's
  /// prompt-cache bucket (Hermes inherits the parent's cache scope).
  final String cacheSessionUuid;
  final int? learningJobId;
  final int? conversationId;
  final int? parentSessionId;
  final int? parentRunId;
  final int? projectId;

  /// Aggregate input tokens across the whole fork; null = unlimited.
  final int? inputTokenBudget;
}

/// How one fork ended and what it changed.
class LearningForkResult {
  const LearningForkResult({
    required this.reason,
    required this.actions,
    required this.inputBudgetExhausted,
    required this.reviewRunId,
    this.errorCode,
    this.admissionFailure,
  });
  final TurnStopReason reason;
  final ReviewActions actions;
  final bool inputBudgetExhausted;
  final int reviewRunId;
  final String? errorCode;
  final AiTransferAdmissionFailure? admissionFailure;
}

/// Runs one background review, `/refine` or curator fork (Hermes
/// `build_cache_parity_fork` + `_run_review_fork`).
///
/// Cache parity: the request carries the parent's frozen system prompt and
/// tool schemas byte for byte, on the same model, with the parent's rows
/// replayed as an ephemeral prefix; the whitelist only restricts dispatch.
class LearningForkRunner {
  LearningForkRunner({
    required this.sessions,
    required this.runs,
    required this.jobs,
    required this.registry,
    required this.contexts,
    required this.gateway,
    required this.loopFactory,
    required this.promptAssembler,
    this.traceWriter = const NoopAgentTraceWriter(),
  });

  final SessionStore sessions;
  final AgentRunRepository runs;
  final AgentLearningJobRepository jobs;
  final ToolRegistry registry;
  final RuntimeRunContextRegistry contexts;
  final RuntimeCapabilityGateway gateway;
  final LearningLoopFactory loopFactory;
  final PromptAssembler promptAssembler;

  /// Shared writer for the fork scope.
  final AgentTraceWriter traceWriter;

  /// [onStarted] receives the fork's token as soon as it exists, so a live
  /// turn can cancel it; it returns false when the job was cancelled first.
  Future<LearningForkResult> run(
    LearningForkSpec spec, {
    required bool Function(AgentRunCancellationToken token) onStarted,
  }) async {
    spec.authority.privacyPolicy?.requireCurrent();
    final jobId = spec.learningJobId;
    if (jobId == null) {
      throw StateError('A learning fork requires a durable job');
    }
    final job = await jobs.byId(jobId);
    if (job.jobUuid != spec.jobUuid) {
      throw StateError('Learning fork job identity changed');
    }
    final (session, run) = await jobs.createLinkedReview(
      jobId: jobId,
      attempt: job.attempts,
      runs: runs,
      sessions: sessions,
      create: () async {
        final session = await sessions.createSession(
          kind: AgentSessionKind.review,
          conversationId: spec.conversationId,
          parentSessionId: spec.parentSessionId,
          parentRunId: spec.parentRunId,
        );
        final run = await runs.createRun(
          query: spec.title,
          title: spec.title,
          parentRunId: spec.parentRunId,
          conversationId: spec.conversationId,
          runType: spec.runType,
          metadata: {
            'agentRuntimeVersion': 2,
            'sessionUuid': session.sessionUuid,
            'learningJobUuid': spec.jobUuid,
            'modelProvider': spec.model.provider.name,
            'modelId': spec.model.id,
            'modelSupportsTools': true,
            'modelSupportsVision': spec.model.supportsVision,
            'modelSupportsZdr': spec.model.supportsZdr,
            'zdrEnabled': spec.authority.privacyPolicy?.zdrEnabled ?? false,
            'privateChat': false,
            agentPermissionsMetadataKey: reviewPermissionState().toJson(),
            'attachedProjectId': ?spec.projectId,
            'v2ToolCallCount': 0,
          },
        );
        return (run.id, (session, run));
      },
    );
    final lease = spec.authority.acquireBackgroundLease;
    final token = AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId ?? run.id.toString(),
      initialMaxToolIterations: spec.policy.maxIterations,
      localDataIdentity: spec.authority.identity,
      admissionBarrier: spec.authority.barrier,
      transferOperation: spec.authority.transferOperation,
      acquireBackgroundLease: lease == null
          ? null
          : () => lease(
              run.syncId ?? run.id.toString(),
              spec.model.name,
              spec.conversationId,
            ),
    );
    if (!onStarted(token)) token.cancel();
    final recorder = RecordingMemoryBatchApplier();
    final ledger = SkillReadLedger();
    final scope = RuntimeTurnScope(
      run: run,
      trace: traceWriter.open(
        runId: run.syncId ?? run.id.toString(),
        sessionId: session.sessionUuid,
        conversationId: spec.conversationId?.toString(),
        parentRunId: spec.parentRunId == null
            ? null
            : (await runs.getRun(spec.parentRunId!)).syncId ??
                  spec.parentRunId.toString(),
      ),
      session: session,
      kind: spec.kind,
      model: spec.model,
      workspace: WorkspaceScopeBinding(
        conversationId: spec.conversationId,
        projectId: spec.projectId,
      ),
      token: token,
      surface: registry.restore(
        spec.prompt.surface,
        dispatchWhitelist: spec.whitelist,
      ),
      skillLedger: ledger,
      skillViews: SkillReadSession(ledger),
      memoryApplier: recorder,
      trustedUrlFetchHosts: const {},
      attended: spec.attended,
      // Attended learning forks are the user's explicit /refine command.
      analytics: TurnAnalytics(composerAsked: spec.attended),
      skillActor: spec.skillActor,
      userRequestedSkillEdit: false,
      privateChat: false,
      projectId: spec.projectId,
      settings: spec.settings,
      learningJobId: spec.learningJobId,
    );
    final budget = _InputBudgetGateway(gateway, spec.inputTokenBudget);
    contexts.bind(run.id, scope);
    var reason = TurnStopReason.modelFailed;
    String? errorCode;
    AiTransferAdmissionFailure? admissionFailure;
    try {
      if (spec.authority.privacyPolicy case final policy?) {
        token.bindPrivacyPolicy(policy);
      }
      token.throwIfCancelled();
      await runs.updateRun(id: run.id, status: AgentRunStatus.running);
      await token.resumeBackgroundLease();
      final handle = loopFactory(budget).start(
        TurnRequest(
          scope: scope,
          prompt: spec.prompt,
          newInput: [
            SessionMessageDraft(
              role: SessionRole.user,
              kind: SessionMessageKind.normal,
              content: [SessionTextPart(spec.userMessage)],
              turnRunId: run.id,
            ),
          ],
          policy: spec.policy,
          steering: SteeringQueueImpl()..close(),
          ephemeralPrefix: spec.prefix,
          cacheDirectives: promptAssembler.cacheDirectives(
            prompt: spec.prompt,
            model: spec.model,
            sessionUuid: spec.cacheSessionUuid,
            kind: spec.kind,
          ),
        ),
      );
      await gateway.registerTurn(scope, handle.outcome.then((_) {}));
      final outcome = await handle.outcome;
      reason = outcome.reason;
      errorCode = outcome.errorCode;
      admissionFailure = outcome.admissionFailure;
      // log-hygiene: ignore a cancelled lease is recorded as the job's
      // cancelled status
    } on AgentRunCancelledException {
      reason = TurnStopReason.cancelled;
    } on AiTransferAdmissionException catch (error) {
      reason = TurnStopReason.consentBlocked;
      admissionFailure = error.reason;
    } finally {
      try {
        contexts.unbind(run.id);
        await token.releaseBackgroundLease();
        await runs.markRunTerminalIfActive(
          id: run.id,
          status: switch (reason) {
            TurnStopReason.completed ||
            TurnStopReason.iterationCapSummary ||
            TurnStopReason.timeCapSummary ||
            TurnStopReason.iterationCapNoSummary ||
            TurnStopReason.timeCapNoSummary => AgentRunStatus.completed,
            TurnStopReason.cancelled => AgentRunStatus.cancelled,
            _ when budget.exhausted => AgentRunStatus.completed,
            _ => AgentRunStatus.failed,
          },
          metadataPatch: {
            AgentRunLifecycle.statusReason: budget.exhausted
                ? 'review_input_budget'
                : reason.name,
            if (admissionFailure != null)
              'privacyAdmissionFailure': admissionFailure.name,
          },
        );
      } catch (error, stackTrace) {
        Error.throwWithStackTrace(
          LearningForkCleanupFailure(error),
          stackTrace,
        );
      }
    }
    final rows = await sessions.messagesForRun(session.id, run.id);
    return LearningForkResult(
      reason: reason,
      actions: collectReviewActions(
        reviewRows: rows,
        prefix: spec.prefix,
        memoryRecords: recorder.records,
      ),
      inputBudgetExhausted: budget.exhausted,
      reviewRunId: run.id,
      errorCode: errorCode,
      admissionFailure: admissionFailure,
    );
  }

  /// Receipts from a fork that a previous process started but never
  /// finished. Memory undo tokens died with that process; skill versions
  /// survive in the ledger, so those stay undoable.
  Future<ReviewActions> recoverActions(int reviewRunId) async {
    final AgentRun run;
    try {
      run = await runs.getRun(reviewRunId);
      // log-hygiene: ignore a pruned run has no rows to recover; the
      // retry still runs
    } on StateError {
      return ReviewActions.empty;
    }
    final uuid = runs.decodeMetadata(run.metadata)['sessionUuid'];
    final session = uuid is String
        ? await sessions.getSessionByUuid(uuid)
        : null;
    if (session == null) return ReviewActions.empty;
    return collectReviewActions(
      reviewRows: await sessions.messagesForRun(session.id, run.id),
      prefix: const [],
    );
  }
}

/// Hermes `_review_input_budget_exhausted`: once the fork's summed input
/// tokens reach the budget, the NEXT model request is refused, so the
/// crossing request (and its tool calls) still completes.
class _InputBudgetGateway implements RuntimeCapabilityGateway {
  _InputBudgetGateway(this._inner, this._budget);

  final RuntimeCapabilityGateway _inner;
  final int? _budget;
  int _used = 0;
  bool exhausted = false;

  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async {
    final budget = _budget;
    if (budget != null && _used >= budget) {
      exhausted = true;
      throw const BudgetExceededException('review_input_budget');
    }
    return _inner.admitPaidModelCall(turn, model);
  }

  @override
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  }) {
    _used += usage?.promptTokens ?? 0;
    return _inner.recordModelCallUsage(
      turn,
      model: model,
      generationId: generationId,
      usage: usage,
      admission: admission,
      failure: failure,
    );
  }

  @override
  Future<KernelInvocationResult> invoke(KernelInvocationRequest request) =>
      _inner.invoke(request);

  @override
  AgentPermissionDecision preview(
    RuntimeTurnScope turn,
    String kernelName,
    Map<String, Object?> arguments,
  ) => _inner.preview(turn, kernelName, arguments);

  @override
  AgentCapabilityDefinition? definition(String kernelName) =>
      _inner.definition(kernelName);

  @override
  Future<void> recordSearchSourceUrls(
    RuntimeTurnScope turn,
    Iterable<String> urls,
  ) => _inner.recordSearchSourceUrls(turn, urls);

  @override
  Future<void> registerTurn(RuntimeTurnScope turn, Future<void> completion) =>
      _inner.registerTurn(turn, completion);

  @override
  Future<void> cancelTurn(String runSyncId) => _inner.cancelTurn(runSyncId);

  @override
  void setParkedPauseResumer(
    RuntimeV2PauseResumer resumer, {
    required PrivacyPolicySource privacyPolicy,
  }) => _inner.setParkedPauseResumer(resumer, privacyPolicy: privacyPolicy);
}

/// Rebuilds the model a turn ran on from its run metadata, the same way the
/// facade restores an interrupted turn.
UnifiedModel? modelFromRunMetadata(Map<String, dynamic> metadata) {
  final id = metadata['modelId'];
  final provider = ApiProviderType.values
      .where((value) => value.name == metadata['modelProvider'])
      .firstOrNull;
  if (id is! String || provider == null) return null;
  return UnifiedModel(
    id: id,
    name: id,
    provider: provider,
    supportsTools: metadata['modelSupportsTools'] == true,
    supportsVision: metadata['modelSupportsVision'] == true,
    supportsZdr:
        (metadata['modelSupportsZdr'] ?? metadata['zdrEnabled']) == true,
  );
}
