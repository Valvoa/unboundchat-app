// SPDX-License-Identifier: MIT
part of 'turn_loop_test.dart';

/// A request whose work clock started on [clock] and has used [elapsed].
TurnRequest _clockedRequest(_Rig rig, BudgetClock clock, Duration elapsed) {
  final request = rig.request();
  TurnWorkBudget.begin(
    request.scope,
    request.policy,
    now: () => clock.now,
    timer: clock.timer,
  );
  clock.advance(elapsed);
  return request;
}

// A 4 s research limit keeps a 1 s closing reserve: work stops at 3 s.
const _researchLimit = Duration(seconds: 4);
const _researchFence = Duration(seconds: 3);

void timeCapTurnTests() {
  test(
    'expired research time budget reports a time cap with summary',
    () async {
      final clock = BudgetClock();
      final rig = _Rig([
        const StreamingChunk(content: 'Report from the work so far.'),
      ], researchLimits: const ResearchLimits(work: _researchLimit));
      final outcome = await _startResearch(
        rig,
        base: _clockedRequest(rig, clock, _researchFence),
      ).outcome;
      final l10n = researchLocalizations();
      expect(outcome.reason.name, 'timeCapSummary');
      expect(outcome.iterationsUsed, 0);
      expect(
        outcome.finalText,
        'Report from the work so far.\n\n'
        '## ${l10n.researchProgressGapsLabel}\n${l10n.hermesProblemTimedOut}',
      );
      expect(rig.store.rows.last.text, outcome.finalText);
      expect(rig.service.calls, 1);
    },
  );

  test('research deadline during a model call keeps its time reason', () async {
    final stalled = Completer<StreamingChunk>();
    final clock = BudgetClock();
    final rig = _Rig([
      stalled.future,
      const StreamingChunk(content: 'Partial report.'),
    ], researchLimits: const ResearchLimits(work: _researchLimit));
    rig.service.onCall = (call) {
      if (call == 1) scheduleMicrotask(() => clock.advance(_researchFence));
    };
    try {
      final outcome = await _startResearch(
        rig,
        base: _clockedRequest(rig, clock, Duration.zero),
      ).outcome;
      expect(outcome.reason.name, 'timeCapSummary');
      expect(outcome.finalText, contains('Partial report.'));
      expect(rig.service.calls, 2);
    } finally {
      stalled.complete(const StreamingChunk(content: 'Late reply'));
    }
  });

  test(
    'time budget keeps its reason when the reserved report times out',
    () async {
      final stalled = Completer<StreamingChunk>();
      final clock = BudgetClock();
      final rig = _Rig([
        stalled.future,
      ], researchLimits: const ResearchLimits(work: _researchLimit));
      // The report call stalls past the 1 s closing window.
      rig.service.onCall = (_) =>
          scheduleMicrotask(() => clock.advance(const Duration(seconds: 1)));
      try {
        final outcome = await _startResearch(
          rig,
          base: _clockedRequest(rig, clock, _researchFence),
        ).outcome;
        expect(outcome.reason.name, 'timeCapSummary');
        _expectLocalResearchReport(rig, outcome);
      } finally {
        stalled.complete(const StreamingChunk(content: 'Late report'));
      }
    },
  );

  test('a delegated child deadline reports a time summary', () async {
    final rig = _Rig([const StreamingChunk(content: 'Child summary.')]);
    final request = _clockedRequest(rig, BudgetClock(), _researchFence);
    final parent = ResearchCompletion(
      const ResearchLimits(childWork: _researchLimit),
    )..bindChild(request.scope.token, goal: 'Child topic');
    try {
      final outcome = await rig.loop.start(request).outcome;
      final l10n = researchLocalizations();
      expect(outcome.reason.name, 'timeCapSummary');
      expect(
        outcome.finalText,
        'Child summary.\n\n'
        '## ${l10n.researchProgressGapsLabel}\n${l10n.hermesProblemTimedOut}',
      );
      expect(rig.store.rows.last.text, outcome.finalText);
      expect(outcome.iterationsUsed, 0);
    } finally {
      parent.close(request.scope);
    }
  });

  test('research step cap still reports a step summary', () async {
    final rig = _Rig([
      const StreamingChunk(content: 'Step summary.'),
    ], researchLimits: const ResearchLimits(steps: 0));
    final outcome = await _startResearch(rig).outcome;
    expect(outcome.reason, TurnStopReason.iterationCapSummary);
  });

  for (final (index, error) in <Exception>[
    TimeoutException('model deadline'),
    OpenRouterException('response deadline', code: ApiErrorCode.timeout),
    DioException(
      requestOptions: RequestOptions(),
      type: DioExceptionType.receiveTimeout,
    ),
    OpenRouterException('request timed out', statusCode: 408),
  ].indexed) {
    test(
      'exhausted model timeout reports time cap: ${error.runtimeType} ($index)',
      () async {
        final rig = _Rig([error, error, error]);
        final outcome = await rig.start().outcome;
        expect(outcome.reason.name, 'timeCapNoSummary');
        expect(rig.service.calls, 3);
        expect(
          rig.store.rows.last.display.extra['runtimeNoticeKey'],
          'agentRuntimeTimeCapNoSummary',
        );
      },
    );
  }

  test('a step cap keeps its reason when its summary times out', () async {
    final rig = _Rig(
      [
        _toolChunk('read_file'),
        for (var i = 0; i < 3; i++) TimeoutException('summary deadline'),
      ],
      specs: [readSpec],
    );
    final outcome = await rig
        .start(policy: const TurnPolicy(maxIterations: 1))
        .outcome;
    expect(outcome.reason, TurnStopReason.iterationCapNoSummary);
  });

  test('a fallback can finish after primary model timeouts', () async {
    final rig = _Rig([
      for (var i = 0; i < 3; i++) TimeoutException('primary deadline'),
      const StreamingChunk(content: 'Fallback answer.'),
    ]);
    final outcome = await rig.start(fallback: fallbackModel).outcome;
    expect(outcome.reason, TurnStopReason.completed);
    expect(outcome.finalText, 'Fallback answer.');
    expect(rig.service.calls, 4);
  });

  test('a timeout can still retry and finish normally', () async {
    final rig = _Rig([
      TimeoutException('model deadline'),
      const StreamingChunk(content: 'Recovered answer.'),
    ]);
    final outcome = await rig.start().outcome;
    expect(outcome.reason, TurnStopReason.completed);
    expect(rig.service.calls, 2);
  });

  test('a timed out partial answer keeps text and the time reason', () async {
    final rig = _Rig([
      _Partial(
        const StreamingChunk(content: 'Partial answer.'),
        error: TimeoutException('stream deadline'),
      ),
    ]);
    final outcome = await rig
        .start(
          policy: const TurnPolicy(maxIterations: 5, maxLengthContinuations: 0),
        )
        .outcome;
    expect(outcome.reason.name, 'timeCapNoSummary');
    expect(outcome.finalText, 'Partial answer.');
  });
}
