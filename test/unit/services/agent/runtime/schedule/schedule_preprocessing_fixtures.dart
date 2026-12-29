// SPDX-License-Identifier: MIT
part of 'schedule_engine_test.dart';

void _registerPreprocessingTests(
  ({
    AppDatabase db,
    AgentScheduleJobRepository jobs,
    _Files files,
    _Fire fire,
    DriftScheduleEngine engine,
  })
  Function()
  graph,
  Future<AgentScheduleJob> Function() makeJob,
) {
  Future<AgentScheduleJob> scriptedJob() async {
    final g = graph();
    g.files.values['/home/cron/preprocess.js'] = 'print("private input")';
    return g.jobs.update(
      await makeJob(),
      const AgentScheduleJobsCompanion(
        scriptPath: Value('/home/cron/preprocess.js'),
      ),
    );
  }

  Future<List<SessionMessage>> records(AppDatabase db) async {
    final rows = await db.select(db.agentScheduleOccurrences).get();
    return DriftSessionStore(db).activeMessages(rows.single.sessionId!);
  }

  test(
    'preprocessing records effects and injects stdout before agent dispatch',
    () async {
      final g = graph();
      final job = await scriptedJob();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      g.fire.scriptResultOverride = const ScheduledFireResult.completed(
        'private measured input',
      );
      g.fire.output = 'final analysis';
      g.fire.beforeScript = () async {
        expect(g.fire.agentCalls, 0);
        final rows = await records(g.db);
        expect(rows.single.effect, SessionEffect.unknown);
        expect(rows.single.display.extra['status'], 'started');
      };
      g.fire.beforeResult = () async {
        final rows = await records(g.db);
        expect(rows, hasLength(2));
        expect(rows.last.text, 'private measured input');
        expect(rows.last.display.extra['status'], 'completed');
        expect(rows.every((row) => !row.isSentToModel), isTrue);
      };
      await g.engine.runDue(trigger: ScheduleRunTrigger.appResume);
      expect(g.fire.scriptCalls, 1);
      expect(g.fire.agentCalls, 1);
      expect(g.fire.receivedScript, 'print("private input")');
      expect(g.fire.receivedPrompt, contains(job.prompt));
      expect(g.fire.receivedPrompt, contains('private measured input'));
      expect(
        (await g.db.select(g.db.messages).get()).single.content,
        'final analysis',
      );
      expect((await g.jobs.occurrences(job.id)).single.status, 'completed');
      await g.engine.runDue(trigger: ScheduleRunTrigger.appResume);
      expect(g.fire.scriptCalls, 1);
      expect(logs.join(), contains('phase=schedule_preprocessing'));
      expect(logs.join(), contains('event=agent.capability_execution.started'));
      expect(logs.join(), contains('event=agent.capability_execution.ok'));
      expect(logs.join(), isNot(contains('private')));
    },
  );

  for (final result in [
    const ScheduledFireResult.unknown('script_outcome_unknown'),
    const ScheduledFireResult.failed('script_failed'),
    const ScheduledFireResult.blocked('needs_approval'),
  ]) {
    test(
      'preprocessing ${result.status.name} prevents model dispatch and replay',
      () async {
        final g = graph();
        final job = await scriptedJob();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        g.fire.scriptResultOverride = result;
        await g.engine.runDue(trigger: ScheduleRunTrigger.appResume);
        expect(g.fire.scriptCalls, 1);
        expect(g.fire.agentCalls, 0);
        final occurrence = (await g.jobs.occurrences(job.id)).single;
        expect(occurrence.status, result.status.name);
        expect(occurrence.outcomeCode, result.outcomeCode);
        final rows = await records(g.db);
        expect(rows.last.display.extra['status'], result.status.name);
        expect(rows.last.effect, SessionEffect.unknown);
        await g.engine.runDue(trigger: ScheduleRunTrigger.appResume);
        expect(g.fire.scriptCalls, 1);
        expect(await g.db.select(g.db.messages).get(), isEmpty);
        expect(logs.join(), contains('phase=schedule_preprocessing'));
        expect(
          logs.join(),
          contains(switch (result.status) {
            CronOccurrenceStatus.unknown =>
              'event=agent.runtime_observation.degraded',
            CronOccurrenceStatus.blocked =>
              'event=agent.capability_execution.blocked',
            _ => 'event=agent.capability_execution.failed',
          }),
        );
        expect(logs.join(), contains('errorCode='));
        expect(logs.join(), isNot(contains('private')));
      },
    );
  }

  test(
    'preprocessing timeout remains unknown without model dispatch or replay',
    () async {
      final g = graph();
      final job = await scriptedJob();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      g.fire.beforeScript = () async =>
          throw TimeoutException('private timeout');
      await g.engine.runDue(trigger: ScheduleRunTrigger.appResume);
      expect(g.fire.scriptCalls, 1);
      expect(g.fire.agentCalls, 0);
      final occurrence = (await g.jobs.occurrences(job.id)).single;
      expect(occurrence.status, 'unknown');
      expect(occurrence.outcomeCode, 'timed_out');
      expect((await records(g.db)).single.effect, SessionEffect.unknown);
      expect(logs.join(), contains('event=agent.runtime_cron_fire.timed_out'));
      expect(logs.join(), isNot(contains('private timeout')));
      await g.engine.runDue(trigger: ScheduleRunTrigger.appResume);
      expect(g.fire.scriptCalls, 1);
    },
  );

  for (final refuseResult in [false, true]) {
    test(
      'preprocessing record refusal ($refuseResult) prevents model dispatch',
      () async {
        final g = graph();
        final job = await scriptedJob();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await g.db.customStatement('''
        CREATE TRIGGER refuse_preprocessing BEFORE INSERT ON agent_session_messages
        WHEN NEW.role = 'notice' ${refuseResult ? "AND NEW.effect = 'executed'" : ''}
        BEGIN SELECT RAISE(ABORT, 'private record refusal'); END;
      ''');
        await g.engine.runDue(trigger: ScheduleRunTrigger.appResume);
        expect(g.fire.scriptCalls, refuseResult ? 1 : 0);
        expect(g.fire.agentCalls, 0);
        expect((await g.jobs.occurrences(job.id)).single.status, 'failed');
        expect(
          logs.join(),
          contains('event=agent.runtime_session_write.failed'),
        );
        expect(logs.join(), contains('event=agent.runtime_cron_fire.failed'));
        expect(
          logs.where(
            (line) => line.contains('event=agent.runtime_cron_fire.failed'),
          ),
          everyElement(
            allOf(contains('jobId=${job.id}'), isNot(contains('operationId='))),
          ),
        );
        expect(logs.join(), isNot(contains('private record refusal')));
        if (refuseResult) {
          expect((await records(g.db)).single.effect, SessionEffect.unknown);
        }
        await g.engine.runDue(trigger: ScheduleRunTrigger.appResume);
        expect(g.fire.scriptCalls, refuseResult ? 1 : 0);
      },
    );
  }

  test('Stop joins preprocessing and prevents a late model dispatch', () async {
    final g = graph();
    final job = await scriptedJob();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final entered = Completer<void>();
    final release = Completer<void>();
    g.fire.beforeScript = () async {
      entered.complete();
      await release.future;
    };
    final running = expectLater(
      g.engine.runDue(trigger: ScheduleRunTrigger.appResume),
      throwsA(isA<AgentRunCancelledException>()),
    );
    await entered.future.timeout(const Duration(seconds: 3));
    var stopped = false;
    final stopping = g.engine.stop().then((_) => stopped = true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(stopped, false);
    expect(g.fire.agentCalls, 0);
    release.complete();
    await running;
    await stopping;
    expect(g.fire.scriptCalls, 1);
    expect(g.fire.agentCalls, 0);
    expect((await g.jobs.occurrences(job.id)).single.status, 'unknown');
    expect(logs.join(), contains('event=agent.runtime_cron_fire.cancelled'));
  });
}
