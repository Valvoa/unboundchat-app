// SPDX-License-Identifier: MIT
part of 'turn_loop_test.dart';

/// The real orchestrator admission and usage path under the loop.
class _CostGateway extends _Gateway {
  _CostGateway(this.inner);
  final OrchestratorRuntimeGateway inner;

  /// Completes once the call cut at the fence has recorded its usage.
  final cutRecorded = Completer<void>();

  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) => inner.admitPaidModelCall(turn, model);

  @override
  Future<void> recordModelCallUsage(
    RuntimeTurnScope turn, {
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
  }) async {
    await inner.recordModelCallUsage(
      turn,
      model: model,
      generationId: generationId,
      usage: usage,
      admission: admission,
      failure: failure,
    );
    await super.recordModelCallUsage(
      turn,
      model: model,
      generationId: generationId,
      usage: usage,
      admission: admission,
      failure: failure,
    );
    if (generationId == 'gen-cut' && !cutRecorded.isCompleted) {
      cutRecorded.complete();
    }
  }
}

typedef _BenchOrchestrator =
    AgentOrchestratorService Function(
      AgentRunRepository runs,
      void Function() onWait,
    );

/// An orchestrator whose bill lookup never answers and whose own bill wait
/// is 200 ms, so a closing call reaches the wait on any code.
AgentOrchestratorService _billWaitOrchestrator(
  AgentRunRepository runs,
  void Function() onWait, {
  AgentRunBudgetAdmissionReader? admission,
  AgentRunCostReservationWriter? writer,
  AgentRunCostRecorder? recorder,
  AgentRunCostReconciler? reconciler,
}) => AgentOrchestratorService(
  runRepository: runs,
  costRecorder:
      recorder ??
      ({required runId, required model, required generationId, usage}) =>
          Completer<AgentRunCostRecordResult?>().future,
  costReservationWriter: writer,
  costReconciler: reconciler,
  unpricedCostReader: (_, _) => true,
  costSettlementWaitTimeout: const Duration(milliseconds: 200),
  onCostSettlementWait: (_) => onWait(),
  budgetAdmissionReader: admission,
);

/// A live turn on real run rows whose first call is cut at the fence.
final class _ClosingBench {
  _ClosingBench._(this.db, this.rig, this.request, this.clock, this.waited);

  final AppDatabase db;
  final _Rig rig;
  final TurnRequest request;
  final BudgetClock clock;
  final Completer<void> waited;

  static Future<_ClosingBench> create(
    List<Object> replies, {
    required _BenchOrchestrator orchestrator,
    AgentRunTrace trace = const NoopAgentRunTrace(),
  }) async {
    final db = createTestDatabase();
    final runs = AgentRunRepository(db);
    final run = await runs.createRun(
      query: 'Find it',
      title: 'Closing answer',
      runType: 'agent_v2',
    );
    expect(run.id, 1, reason: 'the rig token names run 1');
    final clock = BudgetClock();
    final waited = Completer<void>();
    final rig = _Rig(
      replies,
      now: () => clock.now,
      gatewayBuilder: (models) => _CostGateway(
        OrchestratorRuntimeGateway(
          orchestrator: orchestrator(runs, () {
            if (!waited.isCompleted) waited.complete();
          }),
          kernel: AgentCapabilityKernel(
            const [],
            runRepository: runs,
            permissionService: AgentPermissionService(runs),
          ),
          models: models,
        ),
      ),
    );
    final request = rig.request(
      policy: TurnPolicy.live,
      runOverride: run,
      identity: db.localDataIdentity,
      trace: trace,
    );
    TurnWorkBudget.begin(
      request.scope,
      request.policy,
      now: () => clock.now,
      timer: clock.timer,
    );
    final gateway = rig.gateway as _CostGateway;
    // The closing request starts only after the cut call registered its
    // unpriced bill, on any code, so its admission meets the bill wait.
    rig.store.beforeAppend = (drafts) async {
      if (drafts.any(
        (draft) => draft.kind == SessionMessageKind.runtimeNudge,
      )) {
        await gateway.cutRecorded.future.timeout(const Duration(seconds: 10));
      }
    };
    return _ClosingBench._(db, rig, request, clock, waited);
  }

  /// Cuts the first call at 8:30 of active time, waits, then reaches the
  /// 10:00 limit. Returns the model calls made by 8:30 and the outcome.
  Future<(int, TurnOutcome)> runToLimit({void Function()? onFirstCall}) async {
    final started = Completer<void>();
    rig.service.onCall = (call) {
      if (call == 1 && !started.isCompleted) {
        onFirstCall?.call();
        started.complete();
      }
    };
    final handle = rig.loop.start(request);
    await started.future.timeout(const Duration(seconds: 10));
    // Let the cut call's first chunk, with its generation id, arrive.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    clock.advance(const Duration(minutes: 8, seconds: 30));
    await Future<void>.delayed(const Duration(seconds: 1));
    final callsAtFence = rig.service.calls;
    clock.advance(const Duration(seconds: 90));
    final outcome = await handle.outcome.timeout(const Duration(seconds: 20));
    return (callsAtFence, outcome);
  }

  Future<void> close() => db.close();
}

/// Keeps each model result's status and fault code.
class _ModelResultTrace extends NoopAgentRunTrace {
  final results = <(AgentTraceStatus?, String?)>[];
  @override
  bool get enabled => true;
  @override
  void record(
    AgentTraceKind kind, {
    AgentTraceStatus? status,
    String? name,
    String? callId,
    String? parentCallId,
    int? attempt,
    int? durationMs,
    String? faultCode,
    String? errorMessage,
    String? errorOrigin,
    Map<String, Object?> data = const {},
  }) {
    if (kind == AgentTraceKind.modelResult) results.add((status, faultCode));
  }
}

/// The rig's request on a root token whose account writes [allowed] decides,
/// the way the account write fence does.
TurnRequest _accountFencedRequest(
  _Rig rig,
  TurnPolicy policy,
  AgentRunTrace trace,
  bool Function() allowed,
) {
  final base = rig.request(policy: policy, trace: trace);
  final scope = base.scope;
  final token = AgentRunCancellationToken(
    runId: 1,
    syncId: 'run-1',
    accountWriteAllowed: (_) => allowed(),
  );
  addTearDown(token.dispose);
  return TurnRequest(
    scope: RuntimeTurnScope(
      run: scope.run,
      session: scope.session,
      kind: scope.kind,
      model: scope.model,
      workspace: scope.workspace,
      token: token,
      surface: scope.surface,
      skillLedger: scope.skillLedger,
      skillViews: scope.skillViews,
      memoryApplier: scope.memoryApplier,
      trustedUrlFetchHosts: scope.trustedUrlFetchHosts,
      attended: scope.attended,
      skillActor: scope.skillActor,
      userRequestedSkillEdit: scope.userRequestedSkillEdit,
      privateChat: scope.privateChat,
      projectId: scope.projectId,
      settings: scope.settings,
      trace: trace,
    ),
    prompt: base.prompt,
    newInput: base.newInput,
    policy: base.policy,
    steering: base.steering,
  );
}

const _oneMinute = TurnPolicy(
  maxIterations: 50,
  activeWorkBudget: Duration(minutes: 1),
);

List<String> _captureLogs() {
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return logs;
}

/// Serializes as usual, but inflates one row of the closing request only.
class _InflatingContext extends _Context {
  _InflatingContext(this.role, this.chars);
  final String role;
  final int chars;

  @override
  Future<List<ChatMessage>> serialize(
    TurnRequest request,
    List<SessionMessage> active,
    UnifiedModel model,
  ) async {
    final rows = await super.serialize(request, active, model);
    if (TurnWorkBudget.forTurn(request.scope)?.summarizing != true) {
      return rows;
    }
    final index = rows.lastIndexWhere((row) => row.role == role);
    return [
      for (var i = 0; i < rows.length; i++)
        i == index
            ? ChatMessage(
                role: rows[i].role,
                content: '${rows[i].content}${'x' * chars}',
                toolCallId: rows[i].toolCallId,
                toolCalls: rows[i].toolCalls,
              )
            : rows[i],
    ];
  }
}

/// Fails the closing admission with an error that is not a budget verdict.
class _PendingClosingGateway extends _Gateway {
  int admissions = 0;
  @override
  Future<GenerationAdmissionReservation?> admitPaidModelCall(
    RuntimeTurnScope turn,
    UnifiedModel model,
  ) async {
    if (++admissions > 1) throw const _PendingCostException();
    return null;
  }
}

/// Starts a 1 min turn whose first call never answers; the fence is 45 s.
Future<TurnOutcome?> _cutAtFence(
  WidgetTester tester,
  _Rig rig, {
  Duration pumped = const Duration(minutes: 1),
}) async {
  TurnOutcome? outcome;
  unawaited(
    rig
        .start(
          policy: const TurnPolicy(
            maxIterations: 50,
            activeWorkBudget: Duration(minutes: 1),
          ),
        )
        .outcome
        .then((value) => outcome = value),
  );
  await tester.pump();
  await tester.pump(pumped);
  await tester.pump();
  return outcome;
}

void closingAnswerTests() {
  group('the call cut at the time limit', () {
    testWidgets('a Stop before the limit stays cancelled', (tester) async {
      final pending = Completer<StreamingChunk>();
      final trace = _ModelResultTrace();
      final rig = _Rig([pending.future], now: tester.binding.clock.now);
      final handle = rig.loop.start(
        rig.request(policy: _oneMinute, trace: trace),
      );
      TurnOutcome? outcome;
      unawaited(handle.outcome.then((value) => outcome = value));
      await tester.pump();
      await tester.pump(const Duration(seconds: 10));
      handle.cancel();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      try {
        expect(rig.service.calls, 1);
        expect(trace.results, [
          (AgentTraceStatus.cancelled, AgentFaultCode.cancelled),
        ]);
      } finally {
        pending.complete(const StreamingChunk(content: 'Late answer'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
      }
      expect(outcome?.reason, TurnStopReason.cancelled);
      expect(trace.results, hasLength(1));
    });

    testWidgets('a Stop during the closing call stays cancelled', (
      tester,
    ) async {
      final cut = Completer<StreamingChunk>();
      final closing = Completer<StreamingChunk>();
      final trace = _ModelResultTrace();
      final rig = _Rig([
        cut.future,
        closing.future,
      ], now: tester.binding.clock.now);
      final handle = rig.loop.start(
        rig.request(policy: _oneMinute, trace: trace),
      );
      TurnOutcome? outcome;
      unawaited(handle.outcome.then((value) => outcome = value));
      await tester.pump();
      // Work stops at the fence, 45 s: the closing reserve is 25% of 1 min.
      await tester.pump(const Duration(seconds: 45));
      await tester.pump(const Duration(seconds: 1));
      expect(rig.service.calls, 2, reason: 'the closing call started');
      // The limit has passed; the person's Stop is still a Stop.
      handle.cancel();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      try {
        expect(trace.results, [
          (AgentTraceStatus.cancelled, AgentFaultCode.budgetExhausted),
          (AgentTraceStatus.cancelled, AgentFaultCode.cancelled),
        ]);
      } finally {
        cut.complete(const StreamingChunk(content: 'Late answer'));
        closing.complete(const StreamingChunk(content: 'Late closing'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
      }
      expect(outcome?.reason, TurnStopReason.cancelled);
      expect(trace.results, hasLength(2));
    });

    testWidgets('an account change before the cut stays cancelled', (
      tester,
    ) async {
      final pending = Completer<StreamingChunk>();
      final trace = _ModelResultTrace();
      var allowed = true;
      final rig = _Rig([
        pending.future,
        const StreamingChunk(content: 'Never the closing answer.'),
      ], now: tester.binding.clock.now);
      final handle = rig.loop.start(
        _accountFencedRequest(rig, _oneMinute, trace, () => allowed),
      );
      unawaited(handle.outcome);
      await tester.pump();
      await tester.pump(const Duration(seconds: 30));
      // Signing out revokes account writes while the call still runs.
      allowed = false;
      await tester.pump(const Duration(seconds: 15));
      await tester.pump(const Duration(seconds: 1));
      try {
        expect(trace.results, hasLength(rig.service.calls));
        expect(trace.results.first, (
          AgentTraceStatus.cancelled,
          AgentFaultCode.cancelled,
        ));
        expect(
          trace.results.map((result) => result.$2),
          isNot(contains(AgentFaultCode.budgetExhausted)),
        );
      } finally {
        pending.complete(const StreamingChunk(content: 'Late answer'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 30));
      }
    });
  });

  group('closing answer at the time limit', () {
    test(
      'a call cut at the fence still gets a closing model request',
      () async {
        final logs = _captureLogs();
        final trace = _ModelResultTrace();
        final bench = await _ClosingBench.create(
          [
            const _CutOnCancel('gen-cut'),
            const StreamingChunk(content: 'Closing answer from the model.'),
          ],
          orchestrator: _billWaitOrchestrator,
          trace: trace,
        );
        addTearDown(bench.close);
        final (callsAtFence, outcome) = await bench.runToLimit();
        final log = logs.join('\n');
        // The cut call reads "Work time limit"; it stays cancelled, so it is
        // never forwarded as a model fault. One result per call.
        expect(trace.results, [
          (AgentTraceStatus.cancelled, AgentFaultCode.budgetExhausted),
          (AgentTraceStatus.ok, null),
        ]);
        expect(bench.waited.isCompleted, isTrue, reason: 'the bill wait ran');
        expect(callsAtFence, 2, reason: 'the closing call starts at 8:30');
        expect(bench.rig.service.seen, hasLength(2));
        expect(bench.rig.service.toolsByCall[1], isNull);
        expect(outcome.reason, TurnStopReason.budgetExhausted);
        expect(outcome.finalText, 'Closing answer from the model.');
        expect(
          RegExp(
            r'event=agent\.turn_cost_settlement\.timed_out[^\n]*phase=closing',
          ).allMatches(log),
          hasLength(1),
        );
        expect(log, contains('event=agent.runtime_closing_answer.ok'));
        expect(log, contains('settlementWait=timed_out'));
        expect(log, isNot(contains('phase=budget_summary')));
      },
    );

    test(
      'a strict spending limit gets the honest line and a budget_blocked event',
      () async {
        final logs = _captureLogs();
        final ledger = CostReservationLedger();
        final bench = await _ClosingBench.create(
          [
            const _CutOnCancel('gen-cut'),
            const StreamingChunk(content: 'Never sent.'),
          ],
          orchestrator: (runs, onWait) => _billWaitOrchestrator(
            runs,
            onWait,
            admission: ({required model, required identity}) async =>
                _ledgerAdmission(ledger, identity),
            writer: _ledgerWriter(ledger),
          ),
        );
        addTearDown(bench.close);
        final (_, outcome) = await bench.runToLimit();
        final log = logs.join('\n');
        expect(
          outcome.finalText,
          researchLocalizations().agentRuntimeTimeCapNoSummary,
        );
        expect(bench.rig.service.seen, hasLength(1));
        expect(log, contains('event=agent.runtime_closing_answer.degraded'));
        expect(log, contains('cause=budget_blocked'));
        expect(log, contains('timeLimit=true'));
        expect(log, isNot(contains('phase=budget_summary')));
      },
    );

    test(
      'a bill that arrives within the wait lets the closing answer through',
      () async {
        final logs = _captureLogs();
        final ledger = CostReservationLedger();
        final bench = await _ClosingBench.create(
          [
            const _CutOnCancel('gen-cut'),
            const StreamingChunk(content: 'Answer after the bill.'),
          ],
          orchestrator: (runs, onWait) => _billWaitOrchestrator(
            runs,
            onWait,
            admission: ({required model, required identity}) async =>
                _ledgerAdmission(ledger, identity),
            writer: _ledgerWriter(ledger),
            recorder:
                ({
                  required runId,
                  required model,
                  required generationId,
                  usage,
                }) async => const AgentRunCostRecordResult(cost: 0.002),
            reconciler:
                ({
                  required identity,
                  required generationId,
                  required exactCost,
                  required isNewCostEvent,
                  required provider,
                }) => ledger.reserve(
                  identity: identity,
                  generationId: generationId,
                  amount: exactCost,
                  provider: provider,
                  modelId: 'test',
                  now: DateTime.now(),
                ),
          ),
        );
        addTearDown(bench.close);
        final (_, outcome) = await bench.runToLimit();
        expect(outcome.finalText, 'Answer after the bill.');
        expect(bench.rig.service.seen, hasLength(2));
        expect(
          logs.join('\n'),
          contains('event=agent.runtime_closing_answer.ok'),
        );
      },
    );

    testWidgets('work stops at the closing reserve, 8:30 of a 10 min turn', (
      tester,
    ) async {
      final trace = _BudgetTrace();
      final rig = _Rig(
        [
          _toolChunk('read_file'),
          const StreamingChunk(content: 'Closing answer.'),
        ],
        specs: [readSpec],
        now: tester.binding.clock.now,
      );
      rig.gateway.wait = Completer<void>().future;
      TurnOutcome? outcome;
      unawaited(
        rig.loop
            .start(rig.request(trace: trace, policy: TurnPolicy.live))
            .outcome
            .then((value) => outcome = value),
      );
      await tester.pump();
      await tester.pump(const Duration(minutes: 8, seconds: 31));
      expect(rig.service.calls, 2);
      final summarize = trace.records.firstWhere(
        (record) =>
            record.$1 == AgentTraceKind.budget &&
            record.$2['action'] == 'summarize',
      );
      expect(summarize.$2['reserveMs'], 90000);
      expect(summarize.$2['activeMs'], 510000);
      expect(outcome?.finalText, 'Closing answer.');
      final ended = trace.records.lastWhere(
        (record) => record.$1 == AgentTraceKind.runEnded,
      );
      expect(ended.$2['activeMs'] as int, lessThanOrEqualTo(600000));
    });

    testWidgets('a failed closing request is retried once', (tester) async {
      final logs = _captureLogs();
      final stalled = Completer<StreamingChunk>();
      final rig = _Rig([
        stalled.future,
        const SocketException('Synthetic closing drop'),
        const StreamingChunk(content: 'Closing after one retry.'),
      ], now: tester.binding.clock.now);
      final outcome = await _cutAtFence(tester, rig);
      expect(outcome!.finalText, 'Closing after one retry.');
      expect(rig.service.calls, 3);
      expect(logs.join('\n'), contains('attempts=2'));
      stalled.complete(const StreamingChunk(content: 'Late work'));
      await tester.pump();
    });

    testWidgets('two failed closing requests end with a transport cause', (
      tester,
    ) async {
      final logs = _captureLogs();
      final stalled = Completer<StreamingChunk>();
      final rig = _Rig([
        stalled.future,
        const SocketException('Synthetic closing drop'),
        const SocketException('Synthetic closing drop'),
        const StreamingChunk(content: 'Never requested.'),
      ], now: tester.binding.clock.now);
      final outcome = await _cutAtFence(tester, rig);
      final log = logs.join('\n');
      expect(
        outcome!.finalText,
        researchLocalizations().agentRuntimeTimeCapNoSummary,
      );
      expect(rig.service.calls, 3);
      expect(log, contains('event=agent.runtime_closing_answer.degraded'));
      expect(log, contains('cause=transport'));
      expect(log, contains('attempts=2'));
      stalled.complete(const StreamingChunk(content: 'Late work'));
      await tester.pump();
    });

    testWidgets('a closing answer that cannot be saved names persist_failed', (
      tester,
    ) async {
      final logs = _captureLogs();
      final stalled = Completer<StreamingChunk>();
      final rig = _Rig([
        stalled.future,
        const StreamingChunk(content: 'Unsaved answer.'),
      ], now: tester.binding.clock.now);
      rig.store.failAssistantTextAppend = true;
      final outcome = await _cutAtFence(tester, rig);
      final log = logs.join('\n');
      expect(outcome!.reason, TurnStopReason.persistenceFailed);
      expect(log, contains('event=agent.runtime_closing_answer.degraded'));
      expect(log, contains('cause=persist_failed'));
      expect(log, isNot(contains('private transcript write sentinel')));
      stalled.complete(const StreamingChunk(content: 'Late work'));
      await tester.pump();
    });

    testWidgets(
      'a closing admission that fails unexpectedly names unexpected',
      (tester) async {
        final logs = _captureLogs();
        final stalled = Completer<StreamingChunk>();
        final rig = _Rig(
          [stalled.future, const StreamingChunk(content: 'Never requested.')],
          now: tester.binding.clock.now,
          gatewayBuilder: (_) => _PendingClosingGateway(),
        );
        final outcome = await _cutAtFence(tester, rig);
        final log = logs.join('\n');
        expect(
          outcome!.finalText,
          researchLocalizations().agentRuntimeTimeCapNoSummary,
        );
        expect(rig.service.calls, 1);
        expect(log, contains('event=agent.runtime_closing_answer.degraded'));
        expect(log, contains('cause=unexpected'));
        expect(log, isNot(contains('cause=admission_pending')));
        expect(log, contains('failureType=ApplicationError'));
        stalled.complete(const StreamingChunk(content: 'Late work'));
        await tester.pump();
      },
    );

    testWidgets('an oversized closing request is trimmed without a model', (
      tester,
    ) async {
      final logs = _captureLogs();
      final stalled = Completer<StreamingChunk>();
      final rig = _Rig(
        [
          _toolChunk('read_file'),
          stalled.future,
          const StreamingChunk(content: 'Closing from a trimmed request.'),
        ],
        specs: [readSpec],
        now: tester.binding.clock.now,
        contextBuilder: (_, _, _) => _InflatingContext('tool', 900000),
      );
      final outcome = await _cutAtFence(tester, rig);
      expect(rig.service.calls, 3);
      final sent = rig.service.seen.last;
      expect(
        const TokenEstimator().request(sent, const []),
        lessThanOrEqualTo(108800),
      );
      expect(
        sent.where((row) => row.role == 'tool').single.toolCallId,
        'call-1',
      );
      expect(outcome!.finalText, 'Closing from a trimmed request.');
      expect(logs.join('\n'), contains('trimmedRows=1'));
      stalled.complete(const StreamingChunk(content: 'Late work'));
      await tester.pump();
    });

    testWidgets('user text too large for the closing request sends nothing', (
      tester,
    ) async {
      final logs = _captureLogs();
      final stalled = Completer<StreamingChunk>();
      final rig = _Rig(
        [stalled.future, const StreamingChunk(content: 'Never requested.')],
        now: tester.binding.clock.now,
        contextBuilder: (_, _, _) => _InflatingContext('user', 900000),
      );
      final outcome = await _cutAtFence(tester, rig);
      final log = logs.join('\n');
      expect(rig.service.calls, 1);
      expect(
        outcome!.finalText,
        researchLocalizations().agentRuntimeTimeCapNoSummary,
      );
      expect(log, contains('cause=context_overflow'));
      stalled.complete(const StreamingChunk(content: 'Late work'));
      await tester.pump();
    });

    testWidgets('the stop report links pages read and never quotes a tool', (
      tester,
    ) async {
      const marker = 'RAW_TOOL_OUTPUT_MARKER_51c2';
      final stalled = Completer<StreamingChunk>();
      final rig = _Rig(
        [_toolChunk('web_extract'), stalled.future, const StreamingChunk()],
        specs: [_webExtractSpec],
        now: tester.binding.clock.now,
      );
      rig.gateway.resultData = {
        'results': [
          {
            'url': 'https://example.com/a?token=SECRET#frag',
            'final_url': 'https://example.com/a?token=SECRET#frag',
            'status': 'ok',
            'title': '',
            'content': '---\nname: page\n---\n$marker scraped text',
          },
        ],
      };
      final outcome = await _cutAtFence(tester, rig);
      final l10n = researchLocalizations();
      expect(rig.store.rows.any((row) => row.text.contains(marker)), isTrue);
      expect(
        outcome!.finalText,
        '${l10n.agentRuntimeTimeCapNoSummary}\n\n'
        '## ${l10n.sources}\n\n'
        '- [example.com/a](https://example.com/a)',
      );
      for (final row in rig.store.rows.where(
        (row) => row.role == SessionRole.assistant,
      )) {
        expect(row.text, isNot(contains(marker)));
        expect(row.text, isNot(contains('SECRET')));
      }
      stalled.complete(const StreamingChunk(content: 'Late work'));
      await tester.pump();
    });
  });
}

/// The spending-limit exemption for the closing call (Option 1). Removing the
/// closing admission wiring removes these tests; the strict-path test above
/// stays.
void closingAdmissionTests() {
  group('closing admission under a blocking spending limit', () {
    _BenchOrchestrator exempting(
      CostReservationLedger ledger, {
      void Function()? onExemptRequest,
    }) =>
        (runs, onWait) => AgentOrchestratorService(
          runRepository: runs,
          costRecorder:
              ({
                required runId,
                required model,
                required generationId,
                usage,
              }) => Completer<AgentRunCostRecordResult?>().future,
          costReservationWriter: _ledgerWriter(ledger),
          unpricedCostReader: (_, _) => true,
          costSettlementWaitTimeout: const Duration(milliseconds: 200),
          onCostSettlementWait: (_) => onWait(),
          budgetAdmissionReader: ({required model, required identity}) async =>
              _ledgerAdmission(ledger, identity),
          closingAdmissionReader:
              ({
                required model,
                required identity,
                required exemptOperation,
              }) async {
                onExemptRequest?.call();
                return _ledgerClosingAdmission(
                  ledger,
                  identity,
                  exemptOperation,
                );
              },
        );

    test('the cut call\'s unknown price does not refuse the closing', () async {
      final logs = _captureLogs();
      final ledger = CostReservationLedger();
      final bench = await _ClosingBench.create([
        const _CutOnCancel('gen-cut'),
        const StreamingChunk(content: 'Closing within the limit.'),
      ], orchestrator: exempting(ledger));
      addTearDown(bench.close);
      final (_, outcome) = await bench.runToLimit();
      final log = logs.join('\n');
      expect(bench.rig.service.seen, hasLength(2));
      expect(outcome.finalText, 'Closing within the limit.');
      expect(outcome.closing, TurnClosing.model);
      expect(log, contains('event=agent.runtime_closing_answer.ok'));
      expect(log, contains('exemptHold=true'));
    });

    test(
      'a second closing attempt is refused while the first is unpriced',
      () async {
        final logs = _captureLogs();
        final ledger = CostReservationLedger();
        final bench = await _ClosingBench.create([
          const _CutOnCancel('gen-cut'),
          const SocketException('Synthetic closing drop'),
          const StreamingChunk(content: 'Never sent.'),
        ], orchestrator: exempting(ledger));
        addTearDown(bench.close);
        final (_, outcome) = await bench.runToLimit();
        final log = logs.join('\n');
        expect(bench.rig.service.seen, hasLength(2));
        expect(
          outcome.finalText,
          researchLocalizations().agentRuntimeTimeCapNoSummary,
        );
        expect(outcome.closingCause, 'budget_blocked');
        expect(log, contains('cause=budget_blocked'));
      },
    );

    test('another unknown hold still refuses the closing call', () async {
      final logs = _captureLogs();
      final ledger = CostReservationLedger();
      late final _ClosingBench bench;
      bench = await _ClosingBench.create([
        const _CutOnCancel('gen-cut'),
        const StreamingChunk(content: 'Never sent.'),
      ], orchestrator: exempting(ledger));
      addTearDown(bench.close);
      final (_, outcome) = await bench.runToLimit(
        onFirstCall: () => ledger.reserve(
          identity: bench.db.localDataIdentity,
          generationId: 'other-send',
          amount: null,
          provider: ApiProviderType.openRouter,
          modelId: 'other',
          now: DateTime.now(),
        ),
      );
      final log = logs.join('\n');
      expect(bench.rig.service.seen, hasLength(1));
      expect(
        outcome.finalText,
        researchLocalizations().agentRuntimeTimeCapNoSummary,
      );
      expect(log, contains('event=agent.runtime_closing_answer.degraded'));
      expect(log, contains('cause=budget_blocked'));
      expect(log, contains('exemptHold=false'));
    });

    test(
      'a research synthesis after a step cap makes no exempt request',
      () async {
        final logs = _captureLogs();
        final ledger = CostReservationLedger();
        final db = createTestDatabase();
        addTearDown(db.close);
        final runs = AgentRunRepository(db);
        final run = await runs.createRun(
          query: 'Find it',
          title: 'Step cap',
          runType: 'agent_v2',
        );
        var exemptRequests = 0;
        final clock = BudgetClock();
        final rig = _Rig(
          [
            // One step that leaves its bill unknown, then the step cap.
            const StreamingChunk(
              finishReason: 'tool_calls',
              generationId: 'gen-cut',
              toolCalls: [
                {
                  'id': 'call-1',
                  'function': {
                    'name': 'read_file',
                    'arguments': '{"path":"/chat/a"}',
                  },
                },
              ],
            ),
            const StreamingChunk(content: 'Never sent.'),
          ],
          specs: [readSpec],
          researchLimits: const ResearchLimits(steps: 1),
          now: () => clock.now,
          gatewayBuilder: (models) => _CostGateway(
            OrchestratorRuntimeGateway(
              orchestrator: exempting(
                ledger,
                onExemptRequest: () => exemptRequests++,
              )(runs, () {}),
              kernel: AgentCapabilityKernel(
                const [],
                runRepository: runs,
                permissionService: AgentPermissionService(runs),
              ),
              models: models,
            ),
          ),
        );
        final request = rig.request(
          policy: TurnPolicy.live,
          runOverride: run,
          identity: db.localDataIdentity,
        );
        TurnWorkBudget.begin(
          request.scope,
          request.policy,
          now: () => clock.now,
          timer: clock.timer,
        );
        final gateway = rig.gateway as _CostGateway;
        rig.store.beforeAppend = (drafts) async {
          if (drafts.any(
            (draft) => draft.kind == SessionMessageKind.runtimeNudge,
          )) {
            await gateway.cutRecorded.future.timeout(
              const Duration(seconds: 10),
            );
          }
        };
        final outcome = await _startResearch(
          rig,
          base: request,
        ).outcome.timeout(const Duration(seconds: 20));
        final log = logs.join('\n');
        expect(
          ledger
              .entries(db.localDataIdentity)
              .any((row) => row.generationId == 'gen-cut' && row.isUnpriced),
          isTrue,
          reason: 'the step left an unknown hold',
        );
        expect(exemptRequests, 0);
        expect(rig.service.seen, hasLength(1));
        expect(outcome.closing, TurnClosing.canned);
        expect(outcome.closingCause, 'budget_blocked');
        expect(log, contains('event=agent.runtime_closing_answer.degraded'));
        expect(log, contains('cause=budget_blocked'));
        expect(log, contains('timeLimit=false'));
        expect(log, contains('exemptHold=false'));
      },
    );
  });
}

const _webExtractSpec = RuntimeToolSpec(
  name: 'web_extract',
  functionSchema: {'type': 'function'},
  binding: KernelDirectBinding('web_extract'),
  parallelClass: ToolParallelClass.pathScopedReader,
  effectClass: ToolEffectClass.readOnly,
  kernelNames: {'web_extract'},
  familyId: 'web',
);

int _ledgerSequence = 0;

/// A blocking-limit rule over a real ledger: any unknown price refuses,
/// except the one hold named by [exempt].
GenerationAdmissionReservation? _ledgerAdmission(
  CostReservationLedger ledger,
  LocalDataIdentity identity, {
  String? exempt,
}) {
  final now = DateTime.now();
  final totals = ledger.totals(identity, now, exemptUnpricedOperation: exempt);
  if (totals.unpricedDaily || totals.unpricedWeekly || totals.unpricedMonthly) {
    return null;
  }
  final id = 'admission-${_ledgerSequence++}';
  ledger.reserve(
    identity: identity,
    generationId: id,
    amount: null,
    provider: ApiProviderType.openRouter,
    modelId: 'test',
    now: now,
  );
  return GenerationAdmissionReservation(
    identity: identity,
    reservationId: id,
    release: () =>
        ledger.reconcile(identity: identity, generationId: id, now: now),
  );
}

/// [_ledgerAdmission] with [exempt] set aside; like the app, it reports the
/// hold as set aside only while that hold is still unpriced.
({GenerationAdmissionReservation reservation, bool exemptHold})?
_ledgerClosingAdmission(
  CostReservationLedger ledger,
  LocalDataIdentity identity,
  String exempt,
) {
  final setAside = ledger
      .entries(identity)
      .any((row) => row.operationId == exempt && row.isUnpriced);
  final reservation = _ledgerAdmission(ledger, identity, exempt: exempt);
  return reservation == null
      ? null
      : (reservation: reservation, exemptHold: setAside);
}

/// Moves a hold to its generation, keeping its operation id, like the app.
AgentRunCostReservationWriter _ledgerWriter(CostReservationLedger ledger) =>
    ({required model, required generationId, usage, admission}) {
      final hold = admission!;
      ledger.replace(
        identity: hold.identity,
        previousGenerationId: hold.reservationId,
        generationId: generationId,
        amount: null,
        provider: model.provider,
        modelId: model.id,
        now: DateTime.now(),
      );
      hold.transfer();
      return hold.identity;
    };
