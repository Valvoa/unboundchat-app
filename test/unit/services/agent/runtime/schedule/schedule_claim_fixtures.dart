// SPDX-License-Identifier: MIT
part of 'schedule_engine_test.dart';

void _registerExclusiveClaimTests(
  ({
    AppDatabase db,
    AgentScheduleJobRepository jobs,
    _Files files,
    _Fire fire,
    _Notifier notifier,
  })
  Function()
  graph,
  Future<AgentScheduleJob> Function() makeJob,
  DateTime now,
) {
  DriftScheduleEngine engine({Future<void> Function()? prepare}) {
    final g = graph();
    final value = DriftScheduleEngine(
      authority: ScheduleRunAuthority(
        privacyPolicy: runtimePrivacyPolicyFixture,
        identity: g.db.localDataIdentity,
        barrier: LocalDataWorkAdmissionBarrier(g.db.localDataIdentity),
        generation: 0,
        beginTransfer: () => null,
      ),
      registerOwner: (_, _, _) {},
      database: g.db,
      jobs: g.jobs,
      sessions: DriftSessionStore(g.db),
      runs: AgentRunRepository(g.db),
      messages: MessageRepositoryImpl(g.db),
      files: g.files,
      fire: g.fire,
      notifier: g.notifier,
      timeZone: () => 'Europe/Zagreb',
      clock: () => now,
      runMetadata: (_) async {
        await prepare?.call();
        return {};
      },
    );
    addTearDown(value.stop);
    return value;
  }

  Future<ScheduleClaim?> claim(AgentScheduleJob job, DateTime due) =>
      graph().jobs.claim(
        job: job,
        dueAt: due,
        nextDueAt: now.add(const Duration(hours: 1)),
        trigger: 'manualRun',
        now: now,
        force: true,
      );

  Future<void> pending(AgentScheduleJob job, DateTime due) => graph().db
      .into(graph().db.agentScheduleOccurrences)
      .insert(
        AgentScheduleOccurrencesCompanion.insert(
          jobId: job.id,
          dueAt: due,
          status: 'due',
        ),
      );

  List<String> captureLogs() {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    return logs;
  }

  test('exclusive claim duplicate-claim race reserves preparation', () async {
    final g = graph();
    final job = await makeJob();
    final logs = captureLogs();
    final results = await Future.wait([
      claim(job, now),
      claim(job, now.add(const Duration(seconds: 1))),
    ]);
    expect(results.where((row) => row?.shouldRun == true), hasLength(1));
    final rows = await g.jobs.occurrences(job.id);
    expect(rows.map((row) => row.status), ['claimed', 'skipped']);
    expect(rows.last.outcomeCode, 'overlap');
    expect(await claim(job, rows.last.dueAt), isNull);
    expect(logs.join(), contains('reason=overlap'));
    expect(logs.join(), contains('event=agent.runtime_cron_fire.cancelled'));
  });

  test('exclusive claim reclaim race reserves preparation', () async {
    final g = graph();
    final job = await g.jobs.update(
      await makeJob(),
      AgentScheduleJobsCompanion(
        nextDueAt: Value(now.add(const Duration(hours: 1))),
        repeatRemaining: const Value(2),
      ),
    );
    await pending(job, now.subtract(const Duration(minutes: 2)));
    await pending(job, now.subtract(const Duration(minutes: 1)));
    final logs = captureLogs();
    final entered = Completer<void>();
    final release = Completer<void>();
    final first = engine(
      prepare: () async {
        entered.complete();
        await release.future;
      },
    );
    final running = first.runDue(trigger: ScheduleRunTrigger.appResume);
    await entered.future;
    try {
      await engine().runDue(trigger: ScheduleRunTrigger.androidWorker);
      expect(g.fire.agentCalls, 0);
      expect((await g.jobs.occurrences(job.id)).map((row) => row.status), [
        'claimed',
        'skipped',
      ]);
    } finally {
      release.complete();
      await running;
    }
    expect(g.fire.agentCalls, 1);
    expect((await g.jobs.find(job.jobUuid))!.repeatRemaining, 2);
    expect(logs.join(), contains('reason=overlap'));
    expect(logs.join(), contains('phase=schedule_reclaim'));
  });

  for (final status in ['claimed', 'started']) {
    test('exclusive claim reclaim respects existing $status', () async {
      final g = graph();
      final job = await makeJob();
      final reserved = (await claim(job, now))!.occurrence;
      await (g.db.update(g.db.agentScheduleOccurrences)
            ..where((row) => row.id.equals(reserved.id)))
          .write(AgentScheduleOccurrencesCompanion(status: Value(status)));
      await pending(job, now.subtract(const Duration(minutes: 1)));
      final logs = captureLogs();
      await engine().runDue(trigger: ScheduleRunTrigger.androidWorker);
      expect(g.fire.agentCalls, 0);
      final rows = await g.jobs.occurrences(job.id);
      expect(rows.first.status, 'skipped');
      expect(rows.first.outcomeCode, 'overlap');
      expect(rows.last.status, status);
      expect(logs.join(), contains('phase=schedule_reclaim'));
    });
  }

  for (final loseToken in [false, true]) {
    test(
      'exclusive claim fences execution after ${loseToken ? 'token replacement' : 'unknown recovery'}',
      () async {
        final g = graph();
        final job = await makeJob();
        final logs = captureLogs();
        await engine(
          prepare: () async {
            await (g.db.update(
              g.db.agentScheduleOccurrences,
            )..where((row) => row.jobId.equals(job.id))).write(
              AgentScheduleOccurrencesCompanion(
                status: Value(loseToken ? 'claimed' : 'unknown'),
                claimToken: loseToken
                    ? const Value('replacement')
                    : const Value.absent(),
              ),
            );
          },
        ).runDue(trigger: ScheduleRunTrigger.appResume);
        expect(g.fire.agentCalls, 0);
        expect(g.fire.scriptCalls, 0);
        expect(await g.db.select(g.db.messages).get(), isEmpty);
        expect(
          (await g.jobs.occurrences(job.id)).single.status,
          loseToken ? 'claimed' : 'unknown',
        );
        final run = (await g.db.select(g.db.agentRuns).get()).single;
        expect(run.status, AgentRunStatus.cancelled);
        expect(logs.join(), contains('reason=claim_lost'));
        expect(
          logs.join(),
          contains('event=agent.runtime_cron_fire.cancelled'),
        );
      },
    );
  }

  test(
    'exclusive claim stale finish cannot settle replacement or job',
    () async {
      final g = graph();
      final job = await makeJob();
      final old = (await claim(job, now))!.occurrence;
      await (g.db.update(
        g.db.agentScheduleOccurrences,
      )..where((row) => row.id.equals(old.id))).write(
        const AgentScheduleOccurrencesCompanion(
          claimToken: Value('replacement'),
        ),
      );
      final logs = captureLogs();
      await g.jobs.finish(old, status: 'completed');
      expect((await g.jobs.occurrences(job.id)).single.status, 'claimed');
      expect((await g.jobs.find(job.jobUuid))!.lastOutcome, isNull);
      expect(logs.join(), contains('reason=claim_lost'));
    },
  );

  for (final loseToken in [false, true]) {
    test(
      'exclusive claim heartbeat fences ${loseToken ? 'replacement token' : 'terminal status'}',
      () async {
        final g = graph();
        final job = await makeJob();
        final old = (await claim(job, now))!.occurrence;
        final stale = now.subtract(const Duration(minutes: 20));
        await (g.db.update(
          g.db.agentScheduleOccurrences,
        )..where((row) => row.id.equals(old.id))).write(
          AgentScheduleOccurrencesCompanion(
            status: Value(loseToken ? 'started' : 'unknown'),
            claimToken: loseToken
                ? const Value('replacement')
                : const Value.absent(),
            claimedAt: Value(stale),
          ),
        );
        final logs = captureLogs();
        expect(
          await g.jobs.heartbeat(old.id, claimToken: old.claimToken!),
          false,
        );
        expect(
          (await g.jobs.occurrences(job.id)).single.claimedAt!.toUtc(),
          stale,
        );
        expect(logs.join(), contains('phase=schedule_heartbeat'));
        expect(logs.join(), contains('reason=claim_lost'));
        expect(
          logs.join(),
          contains('event=agent.runtime_cron_fire.cancelled'),
        );
      },
    );
  }

  test(
    'exclusive claim same-occurrence reclaim rotates token only once',
    () async {
      final g = graph();
      final job = await makeJob();
      final old = (await claim(job, now))!.occurrence;
      await (g.db.update(
        g.db.agentScheduleOccurrences,
      )..where((row) => row.id.equals(old.id))).write(
        const AgentScheduleOccurrencesCompanion(
          status: Value('due'),
          claimToken: Value(null),
        ),
      );
      final reclaimed = await Future.wait([
        g.jobs.reclaimUnstarted(old, trigger: 'appResume', now: now),
        g.jobs.reclaimUnstarted(old, trigger: 'androidWorker', now: now),
      ]);
      expect(reclaimed.where((row) => row != null), hasLength(1));
      final current = reclaimed
          .whereType<(AgentScheduleJob, AgentScheduleOccurrence)>()
          .single
          .$2;
      expect(current.claimToken, isNot(old.claimToken));
      final logs = captureLogs();
      expect(
        await g.jobs.markStarted(old.id, claimToken: old.claimToken!),
        false,
      );
      expect(
        await g.jobs.markStarted(current.id, claimToken: current.claimToken!),
        true,
      );
      expect(
        await g.jobs.heartbeat(current.id, claimToken: current.claimToken!),
        true,
      );
      await g.jobs.finish(old, status: 'failed');
      expect((await g.jobs.occurrences(job.id)).single.status, 'started');
      await g.jobs.finish(current, status: 'completed');
      expect((await g.jobs.occurrences(job.id)).single.status, 'completed');
      expect((await g.jobs.find(job.jobUuid))!.lastOutcome, 'completed');
      expect(logs.join(), contains('reason=claim_lost'));
    },
  );

  test('exclusive claim refuses finish without a token', () async {
    final g = graph();
    final job = await makeJob();
    final old = (await claim(job, now))!.occurrence;
    final logs = captureLogs();
    await g.jobs.finish(
      old.copyWith(claimToken: const Value(null)),
      status: 'completed',
    );
    expect((await g.jobs.occurrences(job.id)).single.status, 'claimed');
    expect((await g.jobs.find(job.jobUuid))!.lastOutcome, isNull);
    expect(logs.join(), contains('phase=schedule_finish'));
    expect(logs.join(), contains('reason=claim_lost'));
  });
}
