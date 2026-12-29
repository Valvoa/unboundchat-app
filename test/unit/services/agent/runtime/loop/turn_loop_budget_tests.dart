// SPDX-License-Identifier: MIT
part of 'turn_loop_test.dart';

class _BudgetTrace extends NoopAgentRunTrace {
  final records = <(AgentTraceKind, Map<String, Object?>)>[];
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
  }) => records.add((kind, data));
}

void turnBudgetTests() {
  test('explicit operation cancellation reaches the whole turn', () async {
    final rig = _Rig([]);
    final request = rig.request();
    final budget = TurnWorkBudget.begin(request.scope, request.policy);
    try {
      await budget.operation(request.scope, (scope) async {
        scope.token.cancel();
      });
      expect(request.scope.token.isCancelled, isTrue);
    } finally {
      budget.end(TurnStopReason.cancelled);
    }
  });

  test('budget revocation keeps the turn open for a stop report', () async {
    final rig = _Rig([]);
    final request = rig.request();
    final budget = TurnWorkBudget.begin(request.scope, request.policy);
    try {
      await budget.operation(request.scope, (scope) async {
        budget.stopWork();
        expect(scope.token.isCancelled, isTrue);
      });
      expect(request.scope.token.isCancelled, isFalse);
    } finally {
      budget.end(TurnStopReason.budgetExhausted);
    }
  });

  testWidgets('budget records cancelled attempt before closing the run trace', (
    tester,
  ) async {
    final pending = Completer<StreamingChunk>();
    final trace = _BudgetTrace();
    final rig = _Rig([
      pending.future,
      const StreamingChunk(content: 'Partial report'),
    ], now: tester.binding.clock.now);
    TurnOutcome? outcome;
    unawaited(
      rig.loop
          .start(
            rig.request(
              trace: trace,
              policy: const TurnPolicy(
                maxIterations: 50,
                activeWorkBudget: Duration(minutes: 1),
              ),
            ),
          )
          .outcome
          .then((value) => outcome = value),
    );
    await tester.pump();
    // Work stops at the fence, 45 s: the closing reserve is 25% of 1 min.
    await tester.pump(const Duration(seconds: 45));
    try {
      expect(outcome!.reason, TurnStopReason.budgetExhausted);
      expect(
        trace.records.where(
          (record) => record.$1 == AgentTraceKind.modelRequest,
        ),
        hasLength(2),
      );
      expect(
        trace.records.where(
          (record) => record.$1 == AgentTraceKind.modelResult,
        ),
        hasLength(2),
      );
      expect(
        trace.records
            .where((record) => record.$1 == AgentTraceKind.modelResult)
            .map((record) => record.$2['status']),
        ['cancelled', 'ok'],
      );
      expect(trace.records.last.$1, AgentTraceKind.runEnded);
    } finally {
      pending.complete(const StreamingChunk(content: 'Late answer'));
      await tester.pump();
    }
  });

  testWidgets('model stall retains active time across a user wait', (
    tester,
  ) async {
    final pending = Completer<StreamingChunk>();
    final rig = _Rig([
      pending.future,
      const StreamingChunk(content: 'Recovered answer'),
    ], now: tester.binding.clock.now);
    final request = rig.request(policy: TurnPolicy.live);
    TurnOutcome? outcome;
    unawaited(rig.loop.start(request).outcome.then((value) => outcome = value));
    await tester.pump();
    final budget = TurnWorkBudget.forTurn(request.scope)!;
    await tester.pump(const Duration(seconds: 20));
    budget.userWait('approval');
    await tester.pump(const Duration(hours: 24));
    expect(outcome, isNull);
    expect(rig.service.calls, 1);
    budget.userWait(null);
    await tester.pump(const Duration(seconds: 69));
    expect(outcome, isNull);
    await tester.pump(const Duration(seconds: 1));
    expect(outcome!.reason, TurnStopReason.completed);
    expect(rig.service.calls, 2);
    pending.complete(const StreamingChunk(content: 'Late answer'));
    await tester.pump();
    expect(outcome!.finalText, 'Recovered answer');
  });

  test(
    'interrupted tool-only reply retries without dispatching its cohort',
    () async {
      const call = {
        'id': 'cut-off',
        'function': {'name': 'read_file', 'arguments': '{"path":"/chat/a.md"}'},
      };
      final rig = _Rig(
        [
          const _Partial(
            StreamingChunk(toolCalls: [call]),
            error: SocketException('Synthetic offline reply'),
          ),
          const StreamingChunk(content: 'Recovered without tools'),
        ],
        specs: [readSpec],
      );
      final outcome = await rig.start().outcome;
      expect(outcome.reason, TurnStopReason.completed);
      expect(rig.service.calls, 2);
      expect(rig.gateway.invocations, 0);
      expect(
        rig.store.rows.where((row) => row.role == SessionRole.tool),
        isEmpty,
      );
    },
  );

  test('each turn kind keeps a closing reserve inside its limit', () {
    Duration reserve(TurnPolicy policy, [Duration? limit]) =>
        TurnWorkBudget.reserveFor(policy, limit ?? policy.activeWorkBudget);
    const s = Duration(seconds: 1);
    for (final (policy, limit, expected) in <(TurnPolicy, Duration?, Duration)>[
      (TurnPolicy.live, null, s * 90),
      (TurnPolicy.scheduled, null, s * 90),
      (TurnPolicy.curator, null, s * 90),
      (TurnPolicy.child, null, s * 45),
      (TurnPolicy.review, null, s * 30),
      // Research cuts a live turn to 4:00 and a research child to 1:30.
      (TurnPolicy.live, const Duration(minutes: 4), s * 60),
      (TurnPolicy.child, s * 90, const Duration(milliseconds: 22500)),
      (TurnPolicy.live, const Duration(minutes: 1), s * 15),
      (TurnPolicy.live, const Duration(minutes: 20), s * 90),
    ]) {
      expect(reserve(policy, limit), expected);
    }
    expect(TurnPolicy.live.activeWorkBudget, const Duration(minutes: 10));
    expect(TurnPolicy.child.activeWorkBudget, const Duration(minutes: 3));
    expect(TurnPolicy.review.activeWorkBudget, const Duration(minutes: 2));
  });

  test(
    'trace starts with runStarted and budget and ends with runEnded',
    () async {
      final rig = _Rig([const StreamingChunk(content: 'Answer')]);
      final trace = _BudgetTrace();
      await rig.loop.start(rig.request(trace: trace)).outcome;
      expect(trace.records.take(2).map((entry) => entry.$1), [
        AgentTraceKind.runStarted,
        AgentTraceKind.budget,
      ]);
      expect(trace.records.last.$1, AgentTraceKind.runEnded);
      expect(trace.records.last.$2['stopReason'], 'completed');
    },
  );

  for (final summary in ['answer', 'empty', 'failure']) {
    final fallback = summary != 'answer';
    testWidgets(
      'active deadline delivers $summary report after a slow tool and silent model',
      (tester) async {
        final stalled = Completer<StreamingChunk>();
        final rig = _Rig(
          [
            const StreamingChunk(
              finishReason: 'tool_calls',
              toolCalls: [
                {
                  'id': 'read',
                  'function': {
                    'name': 'read_file',
                    'arguments': '{"path":"/chat/notes.md"}',
                  },
                },
              ],
            ),
            stalled.future,
            if (summary == 'failure')
              OpenRouterException('Synthetic summary failure', statusCode: 400)
            else if (fallback)
              const StreamingChunk()
            else
              const StreamingChunk(
                content: 'I read the notes. The comparison is unfinished.',
              ),
          ],
          specs: [readSpec],
          now: tester.binding.clock.now,
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final tool = Completer<void>();
        rig.gateway.wait = tool.future;
        rig.gateway.resultData = {'text': 'Flight uses an Airbus A320.'};
        final trace = _BudgetTrace();
        final request = rig.request(
          trace: trace,
          policy: const TurnPolicy(
            maxIterations: 50,
            activeWorkBudget: Duration(minutes: 1),
          ),
        );
        TurnOutcome? outcome;
        unawaited(
          rig.loop.start(request).outcome.then((value) {
            outcome = value;
          }),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 40));
        tool.complete();
        await tester.pump();
        expect(rig.service.calls, 2);
        // The fence is at 45 s; the closing call answers inside the reserve.
        await tester.pump(const Duration(seconds: 5));
        expect(outcome, isNotNull);
        expect(outcome!.reason, TurnStopReason.budgetExhausted);
        final log = logs.join('\n');
        if (fallback) {
          // One honest line; a file read is never quoted or linked.
          expect(
            outcome!.finalText,
            researchLocalizations().agentRuntimeTimeCapNoSummary,
          );
          expect(log, contains('event=agent.runtime_closing_answer.degraded'));
          expect(
            log,
            contains(
              summary == 'empty' ? 'cause=empty' : 'cause=model_unavailable',
            ),
          );
        } else {
          expect(outcome!.finalText, contains('comparison is unfinished'));
          expect(log, contains('event=agent.runtime_closing_answer.ok'));
        }
        expect(log, isNot(contains('phase=budget_summary')));
        expect(outcome!.finalText, isNot(contains('Airbus A320')));
        expect(rig.service.calls, 3);
        expect(rig.service.toolsByCall.last, isNull);
        expect(rig.store.rows.last.role, SessionRole.assistant);
        expect(trace.records.first.$1, AgentTraceKind.runStarted);
        expect(trace.records[1].$1, AgentTraceKind.budget);
        expect(trace.records.last.$1, AgentTraceKind.runEnded);
        expect(trace.records.last.$2['activeMs'], 45000);
        final answer = rig.store.rows.last.text;
        stalled.complete(const StreamingChunk(content: 'Late answer'));
        await tester.pump();
        expect(rig.store.rows.last.text, answer);
      },
    );
  }

  testWidgets('user wait pauses the work and watchdog clocks', (tester) async {
    final stalled = Completer<StreamingChunk>();
    final rig = _Rig([
      stalled.future,
      const StreamingChunk(content: 'Partial answer'),
    ], now: tester.binding.clock.now);
    final request = rig.request(
      policy: const TurnPolicy(
        maxIterations: 50,
        activeWorkBudget: Duration(minutes: 1),
      ),
    );
    TurnOutcome? outcome;
    unawaited(
      rig.loop.start(request).outcome.then((value) {
        outcome = value;
      }),
    );
    await tester.pump();
    final budget = TurnWorkBudget.forTurn(request.scope)!;
    await tester.pump(const Duration(seconds: 20));
    budget.userWait('approval');
    await tester.pump(const Duration(hours: 24));
    expect(outcome, isNull);
    expect(budget.active, const Duration(seconds: 20));
    budget.userWait(null);
    await tester.pump(const Duration(seconds: 41));
    expect(outcome!.reason, TurnStopReason.budgetExhausted);
    stalled.complete(const StreamingChunk());
    await tester.pump();
  });

  testWidgets('a child user wait also pauses its parent active clock', (
    tester,
  ) async {
    final parentScope = _Rig([]).request().scope;
    final childScope = _Rig([]).request().scope;
    final parent = TurnWorkBudget.begin(
      parentScope,
      const TurnPolicy(
        maxIterations: 50,
        activeWorkBudget: Duration(minutes: 1),
      ),
      now: tester.binding.clock.now,
    );
    parent.bindChild(childScope.token);
    final child = TurnWorkBudget.begin(
      childScope,
      TurnPolicy.child,
      now: tester.binding.clock.now,
    );
    addTearDown(() {
      child.end(TurnStopReason.cancelled);
      parent.end(TurnStopReason.cancelled);
    });
    await tester.pump(const Duration(seconds: 20));
    child.userWait('approval');
    await tester.pump(const Duration(hours: 24));
    expect(parent.active, const Duration(seconds: 20));
    expect(child.active, const Duration(seconds: 20));
    child.userWait(null);
    await tester.pump(const Duration(seconds: 41));
    expect(parent.exhausted, isTrue);
    expect(childScope.token.isCancelled, isTrue);
    child.end(TurnStopReason.cancelled);
    parent.end(TurnStopReason.budgetExhausted);
  });

  testWidgets('reserved summary times out once and falls back', (tester) async {
    final work = Completer<StreamingChunk>();
    final summary = Completer<StreamingChunk>();
    final rig = _Rig([
      work.future,
      summary.future,
    ], now: tester.binding.clock.now);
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
          .then((value) {
            outcome = value;
          }),
    );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pump();
    // Fence at 45 s, then a 15 s closing window that ends at the limit.
    await tester.pump(const Duration(seconds: 45));
    expect(outcome, isNull);
    await tester.pump(const Duration(seconds: 15));
    expect(outcome!.reason, TurnStopReason.budgetExhausted);
    expect(
      outcome!.finalText,
      researchLocalizations().agentRuntimeTimeCapNoSummary,
    );
    expect(
      logs.join('\n'),
      allOf(
        contains('event=agent.runtime_closing_answer.degraded'),
        contains('cause=timeout'),
      ),
    );
    expect(rig.service.calls, 2);
    work.complete(const StreamingChunk());
    summary.complete(const StreamingChunk(content: 'Late summary'));
    await tester.pump();
  });

  testWidgets(
    'parent active deadline caps a child join and revokes its authority',
    (tester) async {
      final rig = _Rig([], now: tester.binding.clock.now);
      final scope = rig.request().scope;
      final budget = TurnWorkBudget.begin(
        scope,
        const TurnPolicy(
          maxIterations: 50,
          activeWorkBudget: Duration(minutes: 1),
        ),
        now: tester.binding.clock.now,
      );
      final child = AgentRunCancellationToken(runId: 2, syncId: 'child');
      budget.bindChild(child);
      var timedOut = false;
      Object? timeout;
      unawaited(
        budget
            .boundActive(Completer<void>().future, budget.remaining)
            .then<void>(
              (_) {},
              onError: (Object error) {
                timeout = error;
                timedOut = true;
              },
            ),
      );
      await tester.pump(const Duration(minutes: 1));
      expect(timeout, isA<TimeoutException>());
      expect(timedOut, isTrue);
      expect(child.isCancelled, isTrue);
      budget.end(TurnStopReason.budgetExhausted);
    },
  );

  testWidgets(
    'a child joined late ends at the parent fence and leaves the whole reserve',
    (tester) async {
      final trace = _BudgetTrace();
      final rig = _Rig([], now: tester.binding.clock.now);
      final scope = rig.request(trace: trace).scope;
      final budget = TurnWorkBudget.begin(
        scope,
        TurnPolicy.live,
        now: tester.binding.clock.now,
      );
      await tester.pump(const Duration(minutes: 7, seconds: 30));
      final child = AgentRunCancellationToken(runId: 2, syncId: 'child');
      budget.bindChild(child);
      // The delegation join: the child's limit, never past the parent's work.
      const childJoin = Duration(minutes: 3, seconds: 5);
      final within = budget.remaining < childJoin
          ? budget.remaining
          : childJoin;
      Object? joinError;
      unawaited(
        budget
            .boundActive(Completer<void>().future, within)
            .then<void>((_) {}, onError: (Object error) => joinError = error),
      );
      await tester.pump(const Duration(seconds: 59));
      expect(joinError, isNull);
      await tester.pump(const Duration(seconds: 1));
      expect(joinError, isA<TimeoutException>());
      expect(child.isCancelled, isTrue);
      budget.beginSummary();
      final started = trace.records.where(
        (record) =>
            record.$1 == AgentTraceKind.budget &&
            record.$2['action'] == 'closing_started',
      );
      expect(started.single.$2['activeMs'], 510000);
      expect(started.single.$2['windowMs'], 90000);
      budget.end(TurnStopReason.budgetExhausted);
    },
  );
}
