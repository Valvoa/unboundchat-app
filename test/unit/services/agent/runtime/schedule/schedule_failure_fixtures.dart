// SPDX-License-Identifier: MIT
part of 'schedule_engine_test.dart';

void registerScheduleFailureTests(
  ({
    AppDatabase db,
    AgentScheduleJobRepository jobs,
    _Fire fire,
    DriftScheduleEngine engine,
    Future<AgentScheduleJob> Function({
      DateTime? due,
      bool attach,
      bool noAgent,
      String? script,
    })
    makeJob,
  })
  Function()
  fixture,
) {
  test('execution cause is logged before a terminal SQLite refusal', () async {
    final rig = fixture();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await rig.makeJob();
    await rig.db.customStatement('''
      CREATE TRIGGER refuse_terminal BEFORE UPDATE ON agent_schedule_occurrences
      WHEN NEW.status = 'failed'
      BEGIN SELECT RAISE(ABORT, 'private terminal failure'); END;
    ''');
    rig.fire.beforeResult = () async {
      throw const FormatException('private execution failure');
    };
    await expectLater(
      rig.engine.runDue(trigger: ScheduleRunTrigger.foregroundTick),
      throwsA(isA<SqliteException>()),
    );
    expect(logs, contains(contains('errorCode=operation_invalid_format')));
    expect(logs, contains(contains('errorCode=agent_cron_sqlite_constraint')));
    expect(logs.join(), isNot(contains('private')));
  });

  test('provider timeout has unknown effects and a timed-out event', () async {
    final rig = fixture();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final job = await rig.makeJob();
    rig.fire.beforeResult = () async {
      throw DioException(
        requestOptions: RequestOptions(path: 'private request'),
        type: DioExceptionType.receiveTimeout,
        message: 'private timeout',
      );
    };
    await rig.engine.runDue(trigger: ScheduleRunTrigger.foregroundTick);
    final occurrence = (await rig.jobs.occurrences(job.id)).single;
    expect(occurrence.status, 'unknown');
    expect(occurrence.outcomeCode, 'timed_out');
    expect(logs, contains(contains('event=agent.runtime_cron_fire.timed_out')));
    expect(logs, contains(contains('errorCode=provider_timeout')));
    expect(logs.join(), isNot(contains('private')));
  });
}
