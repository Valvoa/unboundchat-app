// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import '../../../../core/async/bounded.dart';
import '../../../../core/database/database.dart' show AgentLearningJob;
import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/data/repositories/agent_learning_job_repository.dart';
import '../../../../features/agent/data/repositories/agent_memory_store_repository.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/domain/runtime/learning_receipt.dart';
import '../../../../features/agent/domain/runtime/runtime_settings.dart';
import '../../../../features/agent/domain/memory_store/memory_store.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/agent/domain/skills/skill_batch_planner.dart';
import '../../../../features/agent/domain/skills/skill_model.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../../privacy/ai_transfer_client_admission.dart'
    show AiTransferAdmissionException, AiTransferAdmissionFailure;
import '../../agent_run_lifecycle.dart';
import '../contracts/learning.dart';
import '../contracts/model_call.dart';
import '../contracts/prompt_types.dart';
import '../contracts/session_store.dart';
import '../contracts/turn_types.dart';
import 'curator_prompt_factory.dart';
import 'review_fork_runner.dart';
import 'review_policy.dart';
import 'review_receipts.dart';
import 'skill_curator.dart';

part 'learning_receipt_mutations.dart';

/// The app's current identity/consent authority for jobs that did not start
/// from a live turn (a restart retry, `/refine`, the curator's LLM pass).
typedef LearningAuthoritySource = Future<LearningRunAuthority?> Function();

/// Registers a startup owner synchronously before readonly policy resolution.
/// Returns the exact hook remover; the production factory is identity pinned.
typedef LearningStartRegistration =
    void Function() Function(void Function() cancel, Future<void> completion);

/// Thrown by [LearningCoordinatorImpl.undo] and
/// [LearningCoordinatorImpl.approveProposal] when the state changed since the
/// receipt was written, or the action is not part of the receipt.
class LearningActionException with LoggableError implements Exception {
  const LearningActionException(this.errorCode);
  @override
  final String errorCode;
}

/// Hermes' self-improvement loop (agent/background_review.py,
/// agent/curator.py) behind the runtime's [LearningCoordinator] contract:
/// post-turn review forks, `/refine`, receipts with undo, the staged memory
/// proposal flow and the skill curator.
class LearningCoordinatorImpl implements LearningCoordinator {
  LearningCoordinatorImpl({
    required this.jobs,
    required this.sessions,
    required this.runs,
    required this.models,
    required this.skills,
    required this.memory,
    required this.forks,
    required this.texts,
    required this.settings,
    required this.authority,
    required this.curatorSchedule,
    this.curatorPrompt,
    this.acquireBackgroundLease,
    this.cronReferencedSkills,
    this.startupSettled,
    this.registerStartOwner,
    DateTime Function()? clock,
    this.forkDeadline = const Duration(minutes: 30),
    this.cancelAckTimeout = const Duration(seconds: 2),
  }) : _clock = clock ?? DateTime.now;

  final AgentLearningJobRepository jobs;
  final SessionStore sessions;
  final AgentRunRepository runs;
  final AgentModelResolver models;
  final SkillRepository skills;
  final MemoryRepository memory;
  final LearningForkRunner forks;
  final HermesPromptTexts texts;
  final AgentRuntimeSettings Function() settings;
  final LearningAuthoritySource authority;
  final LearningStartRegistration? registerStartOwner;
  final CuratorScheduleStore curatorSchedule;
  final CuratorPromptFactory? curatorPrompt;
  final LearningLeaseAcquirer? acquireBackgroundLease;
  final Future<Set<String>> Function()? cronReferencedSkills;

  /// Completes once app startup has failed every run a previous process
  /// left active (`AgentRunRepository.startupReconciliationComplete`). A
  /// retried job waits for it, or its fresh review run would be caught by
  /// that sweep and marked interrupted while it is still running.
  final Future<void> Function()? startupSettled;
  final Duration forkDeadline;

  /// Hermes `_BACKGROUND_REVIEW_CANCEL_TIMEOUT_SECONDS`: a live turn waits
  /// this long for a cancelled review to stop, then proceeds regardless.
  final Duration cancelAckTimeout;
  final DateTime Function() _clock;

  final Map<String, _LiveJob> _live = {};
  DateTime? _lastLiveTurnAt;
  bool _curatorRunning = false;

  /// Completes when every fork started so far has settled (tests, shutdown).
  Future<void> idle() async {
    while (_live.isNotEmpty) {
      await Future.wait([for (final job in _live.values) job.done.future]);
    }
  }

  @override
  Future<void> onTurnFinished({
    required RuntimeTurnScope turn,
    required TurnOutcome outcome,
    required FrozenPrompt prompt,
  }) async {
    if (turn.kind == TurnKind.live) _lastLiveTurnAt = _clock();
    final current = settings();
    final eligibility = reviewEligibility(
      turn: turn,
      outcome: outcome,
      settings: current,
    );
    final conversationId = turn.session.conversationId;
    if (eligibility != ReviewEligibility.eligible || conversationId == null) {
      return;
    }
    // Hermes admits one review per agent at a time
    // (`prepare_background_review_run`); a second trigger is dropped.
    if ((await jobs.activeForConversation(conversationId)).isNotEmpty) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeLearningJobBlocked,
        fields: {'reason': LogValue.token('review_in_progress')},
      );
      return;
    }
    final last = await sessions.lastActive(turn.session.id);
    final kind = reviewJobKind(
      reviewMemory: outcome.reviewMemory,
      reviewSkills: outcome.reviewSkills,
    );
    final job = await jobs.insertPending(
      kind: kind.name,
      conversationId: conversationId,
      sessionId: turn.session.id,
      turnRunId: turn.run.id,
      snapshotThroughSeq: last?.seq,
      modelKey: turn.model.uniqueKey,
      reviewMemory: outcome.reviewMemory,
      reviewSkills: outcome.reviewSkills,
      now: _clock(),
    );
    _launch(
      job,
      (job) => _reviewPlan(
        job,
        session: turn.session,
        prompt: prompt,
        model: turn.model,
        projectId: turn.projectId,
        authority: LearningRunAuthority.fromToken(
          turn.token,
          acquireBackgroundLease: acquireBackgroundLease,
        ),
        attended: false,
      ),
    );
  }

  @override
  Future<void> cancelForConversation(int conversationId) async {
    final active = await jobs.activeForConversation(conversationId);
    if (active.isEmpty) return;
    final waits = <Future<void>>[];
    for (final job in active) {
      await jobs.finish(
        job.id,
        status: LearningJobStatus.cancelled,
        now: _clock(),
      );
      final live = _live[job.jobUuid];
      if (live != null) {
        live.cancel();
        waits.add(live.done.future);
      }
      AppLogger.instance.event(
        LogEvents.agentRuntimeLearningJobCancelled,
        fields: _jobFields(job),
      );
    }
    if (waits.isEmpty) return;
    await boundedOr<void>(
      Future.wait(waits).then((_) {}),
      fallback: null,
      within: cancelAckTimeout,
      onFailure: LogEvents.agentRuntimeLearningCancelTimedOut,
      fields: {'count': LogValue.count(waits.length)},
    );
  }

  @override
  Future<void> resumePendingJobs() async {
    var retried = 0;
    var exhausted = 0;
    for (final job in await jobs.resumable()) {
      if (_live.containsKey(job.jobUuid)) continue;
      if (_learningDisabled(job)) {
        await _finishLearningDisabled(job);
        continue;
      }
      if (job.attempts >= 2) {
        final recovered = await _recoverJobReviewActions(job);
        await jobs.finish(
          job.id,
          status: LearningJobStatus.failed,
          errorCode: AppErrorCode.agentLearningRetryExhausted,
          result: {
            ...jobs.decodeResult(job),
            'actions': recovered.actions
                .map((action) => action.toJson())
                .toList(),
            'skillBase': recovered.skillBase,
          },
          now: _clock(),
        );
        exhausted++;
        continue;
      }
      retried++;
      if (job.kind == LearningJobKind.curatorDeterministic.name) {
        await _runDeterministicCurator(job, _clock());
      } else if (job.kind == LearningJobKind.curatorLlm.name) {
        _launch(job, _curatorPlan, afterStartup: true);
      } else {
        _launch(job, _resumedReviewPlan, afterStartup: true);
      }
    }
    AppLogger.instance.event(
      LogEvents.agentRuntimeLearningResumeObserved,
      fields: {
        'retried': LogValue.count(retried),
        'exhausted': LogValue.count(exhausted),
      },
    );
  }

  @override
  Future<LearningReceipt> refine({
    required int conversationId,
    String? focus,
  }) async {
    final session = await sessions.getChatSession(conversationId);
    final prompt = session?.frozenPrompt;
    final run = await jobs.latestLiveRun(conversationId: conversationId);
    final metadata = run == null
        ? const <String, dynamic>{}
        : runs.decodeMetadata(run.metadata);
    final model = modelFromRunMetadata(metadata);
    final last = session == null ? null : await sessions.lastActive(session.id);
    final toolNames = {...?prompt?.surface.tools.map((tool) => tool.name)};
    final trimmedFocus = focus?.trim();
    final storedFocus = trimmedFocus == null || trimmedFocus.isEmpty
        ? null
        : trimmedFocus;
    if (session == null ||
        prompt == null ||
        model == null ||
        last == null ||
        toolNames.isEmpty ||
        metadata['privateChat'] == true) {
      final skipped = await jobs.insertPending(
        kind: LearningJobKind.refine.name,
        conversationId: conversationId,
        sessionId: session?.id,
        turnRunId: run?.id,
        focus: storedFocus,
        status: LearningJobStatus.skipped,
        errorCode: AppErrorCode.agentLearningContextUnavailable,
        now: _clock(),
      );
      return _receipt(skipped);
    }
    final active = await jobs.activeForConversation(conversationId);
    if (active.isNotEmpty) return _receipt(active.last);
    final job = await jobs.insertPending(
      kind: LearningJobKind.refine.name,
      conversationId: conversationId,
      sessionId: session.id,
      turnRunId: run!.id,
      snapshotThroughSeq: last.seq,
      modelKey: model.uniqueKey,
      reviewMemory: true,
      reviewSkills: toolNames.contains('skill_manage'),
      focus: storedFocus,
      now: _clock(),
    );
    _launch(job, (job) async {
      final current = await _currentAuthority(job);
      if (current == null) throw const _PlanUnavailable();
      return _reviewPlan(
        job,
        session: session,
        prompt: prompt,
        model: model,
        projectId: metadata['attachedProjectId'] as int?,
        authority: current,
        attended: true,
      );
    });
    return _receipt(job);
  }

  @override
  Future<void> maybeRunCurator({required DateTime now}) async {
    if (_curatorRunning) return;
    _curatorRunning = true;
    try {
      final lastLive = _lastLiveTurnAt ?? await jobs.lastLiveTurnAt();
      final gate = await curatorGate(
        store: curatorSchedule,
        now: now,
        lastLiveTurnAt: lastLive,
      );
      if (gate != CuratorGate.run) return;
      // Persist before the pass so a crash mid-pass still counts as a run.
      await curatorSchedule.setLastRunAt(now);
      final job = await jobs.insertPending(
        kind: LearningJobKind.curatorDeterministic.name,
        now: now,
      );
      await _runDeterministicCurator(job, now);
      if (settings().curatorLlmPassEnabled && curatorPrompt != null) {
        final llm = await jobs.insertPending(
          kind: LearningJobKind.curatorLlm.name,
          now: now,
        );
        _launch(llm, _curatorPlan);
      }
    } catch (error, stackTrace) {
      // An idle-timer tick must never throw; the next tick tries again.
      AppLogger.instance.event(
        LogEvents.agentRuntimeCuratorRunFailed,
        fields: {'phase': LogValue.token('schedule')},
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      _curatorRunning = false;
    }
  }

  @override
  Stream<List<LearningReceipt>> watchReceipts(int conversationId) => jobs
      .watchForConversation(conversationId)
      .map((rows) => rows.map(_receipt).toList());

  /// Curator receipts (no conversation), newest first.
  Stream<List<LearningReceipt>> watchCuratorReceipts() =>
      jobs.watchCurator().map((rows) => rows.map(_receipt).toList());

  /// Staged memory proposals still waiting for the user, from every chat,
  /// newest first (Assistant hub → Memory → Pending). Each receipt keeps only
  /// its unresolved [LearningActionKind.memoryProposalStaged] actions, which
  /// [approveProposal] and [undo] (Discard) accept unchanged.
  Stream<List<LearningReceipt>> watchPendingProposals() =>
      jobs.watchStagedMemoryProposals().map(
        (rows) => [
          for (final receipt in rows.map(_receipt))
            if (receipt.actions.any(_isStagedProposal))
              LearningReceipt(
                jobUuid: receipt.jobUuid,
                conversationId: receipt.conversationId,
                turnRunId: receipt.turnRunId,
                status: receipt.status,
                actions: receipt.actions.where(_isStagedProposal).toList(),
                createdAt: receipt.createdAt,
              ),
        ],
      );

  static bool _isStagedProposal(LearningAction action) =>
      action.kind == LearningActionKind.memoryProposalStaged &&
      action.proposalJson != null;

  @override
  Future<void> undo(LearningReceipt receipt, LearningAction action) =>
      _mutateReceipt(receipt, action, approve: false);

  @override
  Future<void> approveProposal(
    LearningReceipt receipt,
    LearningAction action,
  ) => _mutateReceipt(receipt, action, approve: true);

  // ---------------------------------------------------------------------------

  void _launch(
    AgentLearningJob job,
    Future<_ForkPlan> Function(AgentLearningJob job) plan, {
    bool afterStartup = false,
  }) {
    final live = _LiveJob();
    _live[job.jobUuid] = live;
    unawaited(
      live.done.future.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            LogEvents.agentRuntimeLearningJobFailed,
            fields: {
              ..._jobFields(job),
              ...failureReasonFields(
                error,
                fallbackCode: AppErrorCode.agentLearningReviewFailed,
              ),
              'phase': LogValue.token('owned_cleanup'),
            },
            error: error,
            stackTrace: stack,
          );
        },
      ),
    );
    final void Function()? removeCloseHook;
    try {
      removeCloseHook = registerStartOwner?.call(live.cancel, live.done.future);
    } catch (error, stack) {
      // Registration precedes markRunning and every fork effect. The durable
      // row is still queued; a qualified reconstructed graph may retry it.
      if (identical(_live[job.jobUuid], live)) _live.remove(job.jobUuid);
      live.done.completeError(error, stack);
      rethrow;
    }
    final completion = _execute(job, live, plan, afterStartup: afterStartup);
    // Failed terminal persistence is still cleanup debt for the original hook.
    unawaited(
      completion.then<void>(
        (_) {
          if (identical(_live[job.jobUuid], live)) _live.remove(job.jobUuid);
          removeCloseHook?.call();
          if (!live.done.isCompleted) live.done.complete();
        },
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentRuntimeObservationTimedOut
                : LogEvents.agentRuntimeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'learning_coordinator_impl',
              operation: 'launch',
              category: 'agent',
            ),
          );

          if (!live.done.isCompleted) live.done.completeError(error, stack);
        },
      ),
    );
    final deadline = Timer(forkDeadline, () {
      live.deadlineExceeded = true;
      live.cancel();
      AppLogger.instance.event(
        LogEvents.agentRuntimeLearningJobTimedOut,
        fields: {..._jobFields(job), 'phase': LogValue.token('deadline')},
      );
    });
    unawaited(
      completion.then<void>(
        (_) => deadline.cancel(),
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentRuntimeObservationTimedOut
                : LogEvents.agentRuntimeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'learning_coordinator_impl',
              operation: 'launch',
              category: 'agent',
            ),
          );
          return deadline.cancel();
        },
      ),
    );
  }

  bool _learningDisabled(AgentLearningJob job) =>
      job.kind != LearningJobKind.refine.name &&
      !settings().backgroundLearningEnabled;

  Future<void> _finishLearningDisabled(AgentLearningJob job) async {
    await jobs.atomicReceipt(
      memory: memory,
      skills: skills,
      requireCurrent: () {},
      action: () async {
        final currentJob = await jobs.byId(job.id);
        final priorResult = jobs.decodeResult(currentJob);
        final priorActions = priorResult['actions'] as List? ?? const [];
        final resolvedActions = {
          for (final index in _resolved(priorResult))
            if (index >= 0 && index < priorActions.length)
              jsonEncode(priorActions[index]),
        };
        final recovered = await _recoverJobReviewActions(currentJob);
        final actions = [
          for (final action in recovered.actions) action.toJson(),
        ];
        await jobs.finish(
          job.id,
          status: LearningJobStatus.skipped,
          result: {
            ...priorResult,
            'actions': actions,
            'skillBase': recovered.skillBase,
            'resolved': [
              for (var i = 0; i < actions.length; i++)
                if (resolvedActions.contains(jsonEncode(actions[i]))) i,
            ],
          },
          now: _clock(),
        );
      },
    );
    AppLogger.instance.event(
      LogEvents.agentRuntimeLearningJobBlocked,
      fields: {
        ..._jobFields(job),
        'reason': LogValue.token('learning_disabled'),
      },
    );
  }

  Future<LearningRunAuthority?> _currentAuthority(AgentLearningJob job) {
    final live = _live[job.jobUuid];
    if (live == null) throw const _PlanUnavailable();
    return live.read(authority());
  }

  Future<void> _execute(
    AgentLearningJob job,
    _LiveJob live,
    Future<_ForkPlan> Function(AgentLearningJob job) buildPlan, {
    required bool afterStartup,
  }) async {
    final settled = startupSettled;
    if (afterStartup && settled != null) {
      await boundedOr<void>(
        live.read(settled()),
        fallback: null,
        within: const Duration(minutes: 2),
        onFailure: LogEvents.agentRuntimeLearningJobTimedOut,
        fields: {..._jobFields(job), 'phase': LogValue.token('startup')},
      );
    }
    if (live.cancelled) {
      await jobs.finish(
        job.id,
        status: LearningJobStatus.cancelled,
        result: {'deadlineExceeded': live.deadlineExceeded},
        now: _clock(),
      );
      return;
    }
    if (!await jobs.markRunning(job.id, now: _clock())) return;
    if (live.cancelled) {
      await jobs.finish(
        job.id,
        status: LearningJobStatus.cancelled,
        result: {'deadlineExceeded': live.deadlineExceeded},
        now: _clock(),
      );
      return;
    }
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.agentRuntimeLearningJobStarted,
      fields: _jobFields(job),
    );
    final _ForkPlan plan;
    try {
      if (_learningDisabled(job)) {
        throw const _PlanSkipped('learning_disabled', null);
      }
      plan = await buildPlan(job);
      if (_learningDisabled(job)) {
        throw const _PlanSkipped('learning_disabled', null);
      }
      if (live.cancelled) throw const AgentRunCancelledException();
      // log-hygiene: ignore cancellation is persisted and returned as a job receipt.
    } on AgentRunCancelledException {
      await jobs.finish(
        job.id,
        status: LearningJobStatus.cancelled,
        result: {'deadlineExceeded': live.deadlineExceeded},
        now: _clock(),
      );
      return;
    } on _PlanSkipped catch (skip) {
      if (skip.reason == 'learning_disabled') {
        await _finishLearningDisabled(job);
        return;
      }
      AppLogger.instance.event(
        LogEvents.agentRuntimeLearningJobBlocked,
        fields: {
          ..._jobFields(job),
          'reason': LogValue.token(skip.reason),
          if (skip.errorCode != null)
            'errorCode': LogValue.errorCode(skip.errorCode!),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      await jobs.finish(
        job.id,
        status: LearningJobStatus.skipped,
        errorCode: skip.errorCode,
        now: _clock(),
      );
      return;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeLearningJobFailed,
        fields: {
          ..._jobFields(job),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentLearningContextUnavailable,
          ),
          'phase': LogValue.token('plan'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      await jobs.finish(
        job.id,
        status: LearningJobStatus.failed,
        errorCode: AppErrorCode.agentLearningContextUnavailable,
        now: _clock(),
      );
      return;
    }
    try {
      final result = await forks.run(
        plan.spec,
        onStarted: (token) {
          live.token = token;
          return !live.cancelled;
        },
      );
      final actions = _merge(plan.prior, result.actions);
      final (status, errorCode) = _status(result);
      await jobs.finish(
        job.id,
        status: status,
        errorCode: errorCode,
        result: {
          'actions': [for (final action in actions.actions) action.toJson()],
          'skillBase': actions.skillBase,
          'resolved': const <int>[],
          'stopReason': result.reason.name,
          'deadlineExceeded': live.deadlineExceeded,
          'inputBudgetExhausted': result.inputBudgetExhausted,
          if (result.admissionFailure != null)
            'privacyAdmissionFailure': result.admissionFailure!.name,
        },
        now: _clock(),
      );
      AppLogger.instance.event(
        status == LearningJobStatus.completed
            ? LogEvents.agentRuntimeLearningJobOk
            : status == LearningJobStatus.cancelled
            ? LogEvents.agentRuntimeLearningJobCancelled
            : result.reason == TurnStopReason.consentBlocked &&
                  result.admissionFailure != null &&
                  result.admissionFailure !=
                      AiTransferAdmissionFailure.unavailable
            ? LogEvents.agentRuntimeLearningJobBlocked
            : LogEvents.agentRuntimeLearningJobFailed,
        fields: {
          ..._jobFields(job),
          'reason': LogValue.name(result.reason),
          if (errorCode != null) 'errorCode': LogValue.errorCode(errorCode),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'actions': LogValue.count(actions.actions.length),
          'stopReason': LogValue.name(result.reason),
          'inputBudgetExhausted': LogValue.flag(result.inputBudgetExhausted),
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeLearningJobFailed,
        fields: {
          ..._jobFields(job),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentLearningReviewFailed,
          ),
          'phase': LogValue.token('fork'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      await jobs.finish(
        job.id,
        status: LearningJobStatus.failed,
        errorCode: AppErrorCode.agentLearningReviewFailed,
        now: _clock(),
      );
      if (error is LearningForkCleanupFailure) {
        // The job row is truthful, but a failed native release or run terminal
        // write is still debt held by live.done and the partition close hook.
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
  }

  (String, String?) _status(LearningForkResult result) {
    if (result.reason == TurnStopReason.cancelled) {
      return (LearningJobStatus.cancelled, null);
    }
    if (result.inputBudgetExhausted ||
        result.reason == TurnStopReason.completed ||
        result.reason == TurnStopReason.iterationCapSummary ||
        result.reason == TurnStopReason.timeCapSummary ||
        result.reason == TurnStopReason.iterationCapNoSummary ||
        result.reason == TurnStopReason.timeCapNoSummary) {
      return (LearningJobStatus.completed, null);
    }
    return (
      LearningJobStatus.failed,
      result.errorCode ??
          (result.admissionFailure == null
              ? AppErrorCode.agentLearningReviewFailed
              : AiTransferAdmissionException(
                  result.admissionFailure!,
                ).errorCode),
    );
  }

  Future<_ForkPlan> _reviewPlan(
    AgentLearningJob job, {
    required AgentSessionRecord session,
    required FrozenPrompt prompt,
    required UnifiedModel model,
    required int? projectId,
    required LearningRunAuthority authority,
    required bool attended,
    ReviewActions prior = ReviewActions.empty,
  }) async {
    final through = job.snapshotThroughSeq;
    final prefix = [
      for (final row in await sessions.activeMessages(session.id))
        if (through == null || row.seq <= through) row,
    ];
    final current = settings();
    if (!current.backgroundLearningEnabled &&
        job.kind != LearningJobKind.refine.name) {
      throw const _PlanSkipped('learning_disabled', null);
    }
    final whitelist = reviewDispatchWhitelist(
      reviewMemory: job.reviewMemory,
      settings: current,
    );
    final message = reviewUserMessage(
      texts: texts,
      reviewMemory: job.reviewMemory,
      reviewSkills: job.reviewSkills,
      whitelist: whitelist,
      focus: job.focus,
    );
    final budget = reviewInputTokenBudget(
      models.profileFor(model).contextLength,
    );
    final estimate = estimateReviewRequestTokens(
      prompt: prompt,
      prefix: prefix,
      userMessage: message,
    );
    if (estimate > budget) {
      throw const _PlanSkipped(
        'input_cap',
        AppErrorCode.agentLearningInputCapExceeded,
      );
    }
    return _ForkPlan(
      LearningForkSpec(
        jobUuid: job.jobUuid,
        learningJobId: job.id,
        kind: TurnKind.review,
        runType: 'agent_v2_review',
        title: 'Background review',
        policy: TurnPolicy.review,
        skillActor: SkillActor.backgroundReview,
        attended: attended,
        prompt: prompt,
        prefix: prefix,
        userMessage: message,
        whitelist: whitelist,
        model: model,
        settings: current,
        authority: authority,
        cacheSessionUuid: session.sessionUuid,
        conversationId: session.conversationId,
        parentSessionId: session.id,
        parentRunId: job.turnRunId,
        projectId: projectId,
        inputTokenBudget: budget,
      ),
      prior: prior,
    );
  }

  /// Contract §3.19 "Process death": rebuild the prefix from the session and
  /// retry under the app's current authority.
  Future<_ForkPlan> _resumedReviewPlan(AgentLearningJob job) async {
    final sessionId = job.sessionId;
    final session = sessionId == null
        ? null
        : await sessions.getSession(sessionId);
    final prompt = session?.frozenPrompt;
    final turnRunId = job.turnRunId;
    if (session == null || prompt == null || turnRunId == null) {
      throw const _PlanUnavailable();
    }
    final metadata = runs.decodeMetadata(
      (await runs.getRun(turnRunId)).metadata,
    );
    final model = modelFromRunMetadata(metadata);
    if (model == null ||
        (job.modelKey != null && model.uniqueKey != job.modelKey)) {
      throw const _PlanUnavailable();
    }
    final current = await _currentAuthority(job);
    if (current == null) throw const _PlanUnavailable();
    final prior = await _recoverJobReviewActions(job);
    return _reviewPlan(
      job,
      session: session,
      prompt: prompt,
      model: model,
      projectId: metadata['attachedProjectId'] as int?,
      authority: LearningRunAuthority(
        identity: current.identity,
        barrier: current.barrier,
        transferOperation: current.transferOperation,
        privacyPolicy: current.privacyPolicy,
        acquireBackgroundLease:
            current.acquireBackgroundLease ?? acquireBackgroundLease,
      ),
      attended: job.kind == LearningJobKind.refine.name,
      prior: prior,
    );
  }

  /// Hermes `_consolidation_pass` → `_run_llm_review` on the last-used
  /// tool-capable model (D21).
  Future<_ForkPlan> _curatorPlan(AgentLearningJob job) async {
    final factory = curatorPrompt;
    final run = await jobs.latestLiveRun(requireTools: true);
    final model = run == null
        ? null
        : modelFromRunMetadata(runs.decodeMetadata(run.metadata));
    if (factory == null || model == null) throw const _PlanUnavailable();
    final cron = await cronReferencedSkills?.call() ?? const <String>{};
    final candidates = renderCuratorCandidates(
      await skills.all(),
      cronReferenced: cron,
    );
    if (candidates.startsWith('No agent-created skills')) {
      throw const _PlanSkipped('no_candidates', null);
    }
    final current = await _currentAuthority(job);
    if (current == null) throw const _PlanUnavailable();
    final prompt = await factory(model);
    return _ForkPlan(
      LearningForkSpec(
        jobUuid: job.jobUuid,
        learningJobId: job.id,
        kind: TurnKind.curator,
        runType: 'agent_v2_curator',
        title: 'Skill curator',
        policy: TurnPolicy.curator,
        skillActor: SkillActor.curator,
        attended: false,
        prompt: prompt,
        prefix: const [],
        userMessage: curatorUserMessage(texts, candidates),
        whitelist: reviewSkillTools,
        model: model,
        settings: settings(),
        authority: current,
        cacheSessionUuid: job.jobUuid,
      ),
    );
  }

  Future<void> _runDeterministicCurator(
    AgentLearningJob job,
    DateTime now,
  ) async {
    try {
      if (!await jobs.markRunning(job.id, now: now)) return;
      final protected = await cronReferencedSkills?.call() ?? const <String>{};
      final counts = await jobs.atomicReceipt(
        memory: memory,
        skills: skills,
        requireCurrent: () {},
        action: () async {
          final counts = await applyCuratorTransitions(
            skills: skills,
            now: now,
            protectedNames: protected,
          );
          await jobs.finish(
            job.id,
            status: LearningJobStatus.completed,
            result: {
              'actions': [for (final action in counts.actions) action.toJson()],
              'resolved': const <int>[],
              'checked': counts.checked,
              'markedStale': counts.markedStale,
              'archived': counts.archived,
              'reactivated': counts.reactivated,
            },
            now: _clock(),
          );
          return counts;
        },
      );
      AppLogger.instance.event(
        LogEvents.agentRuntimeCuratorRunOk,
        fields: {
          'checked': LogValue.count(counts.checked),
          'markedStale': LogValue.count(counts.markedStale),
          'archived': LogValue.count(counts.archived),
          'reactivated': LogValue.count(counts.reactivated),
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeCuratorRunFailed,
        error: error,
        stackTrace: stackTrace,
      );
      await jobs.finish(
        job.id,
        status: LearningJobStatus.failed,
        errorCode: AppErrorCode.agentLearningReviewFailed,
        now: _clock(),
      );
    }
  }

  LearningReceipt _receipt(AgentLearningJob job) {
    final result = jobs.decodeResult(job);
    final resolved = _resolved(result);
    final raw = result['actions'] as List? ?? const [];
    return LearningReceipt(
      jobUuid: job.jobUuid,
      conversationId: job.conversationId ?? 0,
      turnRunId: job.turnRunId ?? 0,
      status: job.status,
      actions: [
        for (var i = 0; i < raw.length; i++)
          if (!resolved.contains(i) && raw[i] is Map)
            LearningAction.fromJson((raw[i] as Map).cast<String, Object?>()),
      ],
      createdAt: job.createdAt,
    );
  }

  ReviewActions _merge(ReviewActions prior, ReviewActions next) {
    if (prior.actions.isEmpty) return next;
    final base = {...prior.skillBase};
    for (final entry in next.skillBase.entries) {
      final existing = base[entry.key];
      base[entry.key] = existing == null || entry.value < existing
          ? entry.value
          : existing;
    }
    final byName = <String, LearningAction>{};
    final others = <LearningAction>[];
    for (final action in [...prior.actions, ...next.actions]) {
      final name = action.skillName;
      if (name == null) {
        others.add(action);
      } else {
        byName[name] = action;
      }
    }
    return ReviewActions(
      actions: [...others, ...byName.values],
      skillBase: base,
    );
  }

  Map<String, LogValue> _jobFields(AgentLearningJob job) => {
    'jobId': LogValue.number(job.id),
    'kind': LogValue.token(job.kind),
  };
}

class _LiveJob {
  AgentRunCancellationToken? token;
  bool cancelled = false;
  bool deadlineExceeded = false;
  final _cancelled = Completer<void>();
  final done = Completer<void>();

  void cancel() {
    cancelled = true;
    if (!_cancelled.isCompleted) _cancelled.complete();
    token?.cancel();
  }

  Future<T> read<T>(Future<T> future) async {
    if (cancelled) throw const AgentRunCancelledException();
    final value = await Future.any<T>([
      future,
      _cancelled.future.then<T>(
        (_) => throw const AgentRunCancelledException(),
      ),
    ]);
    if (cancelled) throw const AgentRunCancelledException();
    return value;
  }
}

class _ForkPlan {
  const _ForkPlan(this.spec, {this.prior = ReviewActions.empty});
  final LearningForkSpec spec;
  final ReviewActions prior;
}

/// The job cannot start: its session, prompt, model or authority is gone.
class _PlanUnavailable implements Exception {
  const _PlanUnavailable();
}

/// Hermes skips instead of running (input cap, no curator candidates).
class _PlanSkipped implements Exception {
  const _PlanSkipped(this.reason, this.errorCode);
  final String reason;
  final String? errorCode;
}
