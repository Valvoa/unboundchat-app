// SPDX-License-Identifier: MIT
part of 'schedule_paid_composition_regression_test.dart';

class _BrowserEngine extends Fake implements BrowserSessionEngine {
  final held = <String>{};
  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    held.add(sessionId);
    return BrowserNavigationResult.completed(
      session: BrowserSession.create(
        id: sessionId,
        runId: runId,
        currentUrl: url,
        now: DateTime.utc(2026),
      ),
    );
  }

  @override
  Future<void> closeSession(String sessionId) async {
    held.remove(sessionId);
  }
}

class _BrowserCleanup implements BrowserRunCleanup {
  _BrowserCleanup() {
    service = AgentBrowserSessionService(engine: engine);
    addTearDown(service.dispose);
  }
  final engine = _BrowserEngine();
  late final AgentBrowserSessionService service;
  Future<String> open(int runId) async {
    final opened = await service.openUrl(
      runId: runId,
      url: 'https://example.com/synthetic',
    );
    expect(opened.isSuccess, isTrue);
    openRuns.add(runId);
    return opened.sessionId;
  }

  final openRuns = <int>{999999};
  final closed = <int>[];
  Object? error;

  @override
  Future<void> closeRunSessionsBounded(
    int runId, {
    bool preserveTakeover = true,
  }) async {
    closed.add(runId);
    expect(preserveTakeover, isFalse);
    if (error case final value?) throw value;
    await service.closeRunSessionsBounded(
      runId,
      preserveTakeover: preserveTakeover,
    );
    openRuns.remove(runId);
  }
}

void _registerBrowserCleanupTests() {
  test(
    'scheduled budget exhaustion still delivers its partial report',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final fixture = _HeldScheduleFixture(
        db,
        holdModelLookup: false,
        turnLoop: _EndingLoop(TurnStopReason.budgetExhausted),
      );
      final result = (await _invokeScheduled(fixture)).result;
      expect(result.status, CronOccurrenceStatus.completed);
      expect(result.text, 'synthetic result');
      await fixture.barrier.closeAndWait();
    },
  );
  _registerOtherBrowserExits();
  for (final failed in [false, true]) {
    for (final cleanupError in <Object?>[
      null,
      StateError('synthetic close refusal'),
      TimeoutException('synthetic close deadline'),
    ]) {
      test(
        'scheduled ${failed ? 'failure' : 'success'} closes only its browser; cleanup=$cleanupError',
        () async {
          final db = createTestDatabase();
          addTearDown(db.close);
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final fixture = _HeldScheduleFixture(
            db,
            holdModelLookup: false,
            allowPaid: true,
            cleanupError: cleanupError,
            scriptedProvider: ScriptedModel([
              if (failed)
                () => Stream<StreamingChunk>.error(
                  StateError('synthetic model refusal'),
                )
              else
                textReply('synthetic reply'),
            ]),
          );
          final (
            run: run,
            result: result,
            ownSession: ownSession,
            siblingSession: siblingSession,
          ) = await _invokeScheduled(
            fixture,
          );
          expect(fixture.browser.closed, [run.id]);
          expect(fixture.browser.openRuns.contains(999999), isTrue);
          expect(
            fixture.browser.engine.held,
            cleanupError == null
                ? {siblingSession}
                : {siblingSession, ownSession},
          );
          expect(
            fixture.browser.openRuns.contains(run.id),
            cleanupError != null,
          );
          expect(
            result.status,
            failed
                ? CronOccurrenceStatus.failed
                : CronOccurrenceStatus.completed,
          );
          if (cleanupError != null) {
            expect(
              logs.any(
                (line) => line.contains(
                  cleanupError is TimeoutException
                      ? 'agent.browser_session_cleanup.timed_out'
                      : 'agent.browser_session_cleanup.degraded',
                ),
              ),
              isTrue,
            );
          }
          await fixture.barrier.closeAndWait();
        },
      );
    }
  }
}

Future<
  ({
    AgentRun run,
    ScheduledFireResult result,
    String ownSession,
    String siblingSession,
  })
>
_invokeScheduled(
  _HeldScheduleFixture fixture, {
  bool scriptOnly = false,
}) async {
  final db = fixture.db;
  final job = await fixture.createJob();
  final sessions = DriftSessionStore(db);
  final session = await sessions.createSession(
    kind: AgentSessionKind.scheduled,
    scheduleJobId: job.id,
  );
  final run = await fixture.runs.createRun(
    query: 'synthetic request',
    title: 'Scheduled',
    runType: 'agent_v2_scheduled',
  );
  final claim = await fixture.jobs.claim(
    job: job,
    dueAt: fixture.now,
    nextDueAt: fixture.now.add(const Duration(hours: 1)),
    trigger: 'manualRun',
    now: fixture.now,
  );
  final owner = ScheduledRunOwner(
    ScheduleRunAuthority(
      privacyPolicy: fixture.privacy.read,
      identity: db.localDataIdentity,
      barrier: fixture.barrier,
      generation: fixture.barrier.graphGeneration,
      beginTransfer: () => null,
    ),
  );
  owner.policy = await owner.read(
    () => fixture.privacy.read(db.localDataIdentity),
  );
  final token = owner.bind(run, scriptOnly: scriptOnly);
  fixture.orchestrator.runtimeV2Register(
    runId: run.id,
    syncId: run.syncId!,
    token: token,
    completion: owner.completion,
  );
  final ownSession = await fixture.browser.open(run.id);
  final siblingSession = await fixture.browser.open(999999);
  try {
    final result = scriptOnly
        ? await fixture.fire.runScript(
            job: job,
            occurrence: claim!.occurrence,
            session: session,
            run: run,
            owner: owner,
            script: 'print("synthetic")',
          )
        : await fixture.fire.runAgent(
            job: job,
            occurrence: claim!.occurrence,
            session: session,
            run: run,
            owner: owner,
            prompt: job.prompt,
            skills: [],
            continuityPath: '/home/cron/',
          );

    return (
      run: run,
      result: result,
      ownSession: ownSession,
      siblingSession: siblingSession,
    );
  } finally {
    await owner.settle();
  }
}

class _EndingLoop extends Fake implements TurnLoop {
  _EndingLoop(this.reason);
  final TurnStopReason reason;
  @override
  TurnHandle start(TurnRequest request) => _EndingHandle(
    TurnOutcome(
      reason: reason,
      finalText: 'synthetic result',
      iterationsUsed: 1,
      toolCallCount: 0,
      reviewMemory: false,
      reviewSkills: false,
    ),
  );
}

class _EndingHandle extends Fake implements TurnHandle {
  _EndingHandle(this.result);
  final TurnOutcome result;
  @override
  Future<TurnOutcome> get outcome async => result;
}

class _EndingCode extends Fake implements CodeRpcBridge {
  _EndingCode(this.exit);
  final String exit;
  @override
  Future<CodeRpcRunResult> run({
    required RuntimeTurnScope turn,
    required String executeCodeCallId,
    required String code,
    Duration wallClock = const Duration(seconds: 30),
    int maxToolCalls = 50,
    int maxStdoutBytes = 50000,
  }) async {
    if (exit == 'throw') throw StateError('synthetic code refusal');
    return CodeRpcRunResult(
      stdout: 'synthetic result',
      stdoutTruncated: false,
      toolCallsMade: 0,
      timedOut: exit == 'timeout',
      cancelled: exit == 'cancel',
      error: exit == 'failure' ? {'error_type': 'synthetic'} : null,
    );
  }
}

void _registerOtherBrowserExits() {
  for (final reason in [
    TurnStopReason.timeCapNoSummary,
    TurnStopReason.interrupted,
    TurnStopReason.cancelled,
  ]) {
    test('scheduled $reason closes browser and stays UNKNOWN', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final fixture = _HeldScheduleFixture(
        db,
        holdModelLookup: false,
        turnLoop: _EndingLoop(reason),
      );
      final value = await _invokeScheduled(fixture);
      expect(value.result.status, CronOccurrenceStatus.unknown);
      expect(fixture.browser.closed, [value.run.id]);
      expect(fixture.browser.engine.held, {value.siblingSession});
    });
  }
  for (final exit in ['success', 'failure', 'cancel', 'timeout', 'throw']) {
    test('scheduled script $exit closes only its browser', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final fixture = _HeldScheduleFixture(db, scriptBridge: _EndingCode(exit));
      if (exit == 'throw') {
        await expectLater(
          _invokeScheduled(fixture, scriptOnly: true),
          throwsStateError,
        );
        expect(fixture.browser.closed, hasLength(1));
        expect(fixture.browser.engine.held, hasLength(1));
      } else {
        final value = await _invokeScheduled(fixture, scriptOnly: true);
        expect(
          value.result.status,
          exit == 'success'
              ? CronOccurrenceStatus.completed
              : exit == 'failure'
              ? CronOccurrenceStatus.failed
              : CronOccurrenceStatus.unknown,
        );
        expect(fixture.browser.closed, [value.run.id]);
        expect(fixture.browser.engine.held, {value.siblingSession});
      }
    });
  }
}
