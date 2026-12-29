// SPDX-License-Identifier: MIT
part of 'schedule_engine_test.dart';

class _ManageOrigin extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _ManageOrigin(this.token, this.session);
  @override
  final AgentRunCancellationToken token;
  @override
  final AgentSessionRecord session;
  @override
  UnifiedModel get model => const UnifiedModel(
    id: 'test',
    name: 'Test',
    provider: ApiProviderType.openRouter,
  );
}

typedef _UpdateFixture = ({
  AppDatabase db,
  AgentScheduleJobRepository jobs,
  _Files files,
  DriftScheduleEngine engine,
  _Fire fire,
  Future<AgentScheduleJob> Function({
    DateTime? due,
    bool attach,
    bool noAgent,
    String? script,
  })
  makeJob,
});

void _registerUpdateRegressions(_UpdateFixture Function() fixture) {
  Future<_ManageOrigin> origin(_UpdateFixture f) async {
    final token = AgentRunCancellationToken(
      runId: 1,
      syncId: 'manage',
      localDataIdentity: f.db.localDataIdentity,
    );
    addTearDown(token.dispose);
    return _ManageOrigin(
      token,
      await DriftSessionStore(
        f.db,
      ).createSession(kind: AgentSessionKind.scheduled),
    );
  }

  for (final failure in ['prompt', 'repeat', 'storage']) {
    test('rejected script update preserves active script: $failure', () async {
      final f = fixture();
      final job = await f.makeJob(noAgent: true);
      // Use the production create path's existing script location.
      final path = '/home/cron/${job.jobUuid}/script.js';
      final active = await f.jobs.update(
        job,
        AgentScheduleJobsCompanion(scriptPath: Value(path)),
      );
      f.files.values[path] = 'original';
      if (failure == 'storage') {
        await f.db.customStatement(
          "CREATE TRIGGER refuse_job_update BEFORE UPDATE ON agent_schedule_jobs BEGIN SELECT RAISE(ABORT, 'synthetic refusal'); END",
        );
      }
      await expectLater(
        f.engine.manage(
          CronJobCommand('update', {
            'job_id': job.jobUuid,
            'script': 'replacement',
            if (failure == 'prompt') 'no_agent': false,
            if (failure == 'repeat') 'repeat': 'invalid',
          }),
          origin: await origin(f),
        ),
        throwsA(
          failure == 'storage'
              ? isA<SqliteException>()
              : isA<FormatException>(),
        ),
      );
      if (failure == 'storage') {
        await f.db.customStatement('DROP TRIGGER refuse_job_update');
      }
      final stored = (await f.jobs.find(job.jobUuid))!;
      expect(stored.scriptPath, active.scriptPath);
      expect(f.files.values[path], 'original');
      await f.engine.runDue(trigger: ScheduleRunTrigger.appResume);
      expect(f.fire.receivedScript, 'original');
    });
  }
  test(
    'successful script update publishes new bytes after validation',
    () async {
      final f = fixture();
      final job = await f.makeJob(noAgent: true);
      f.files.values[job.scriptPath!] = 'original';
      await f.engine.manage(
        CronJobCommand('update', {
          'job_id': job.jobUuid,
          'script': 'replacement',
        }),
        origin: await origin(f),
      );
      final stored = (await f.jobs.find(job.jobUuid))!;
      expect(f.files.values[job.scriptPath!], 'original');
      expect(f.files.values[stored.scriptPath!], 'replacement');
      await f.engine.runDue(trigger: ScheduleRunTrigger.appResume);
      expect(f.fire.receivedScript, 'replacement');
    },
  );
  test('empty toolset update clears persisted restrictions', () async {
    final f = fixture();
    final job = await f.makeJob();
    final scope = await origin(f);
    await f.engine.manage(
      CronJobCommand('update', {
        'job_id': job.jobUuid,
        'enabled_toolsets': ['web'],
      }),
      origin: scope,
    );
    expect((await f.jobs.find(job.jobUuid))!.enabledToolsetsJson, '["web"]');
    await f.engine.manage(
      CronJobCommand('update', {'job_id': job.jobUuid, 'enabled_toolsets': []}),
      origin: scope,
    );
    expect((await f.jobs.find(job.jobUuid))!.enabledToolsetsJson, isNull);
  });
}
