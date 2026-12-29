// SPDX-License-Identifier: MIT
part of 'schedule_engine_test.dart';

typedef _BoundedScheduleGraph = ({
  AppDatabase db,
  AgentScheduleJobRepository jobs,
  _Files files,
  _Fire fire,
  DriftScheduleEngine engine,
  Future<AgentScheduleJob> Function(bool) makeJob,
});

void _registerBoundedScheduledTextTests(
  _BoundedScheduleGraph Function() graph,
) {
  test(
    'scheduled script preserves complete 2001-line UTF8 source from one immutable snapshot',
    () async {
      final g = graph();
      final text = List.generate(
        2001,
        (i) => '// controlled £ row $i',
      ).join('\n');
      g.files.values['/home/cron/script.js'] = text;
      final job = await g.makeJob(true);
      await g.engine.runDue(trigger: ScheduleRunTrigger.manualRun);
      expect(g.fire.scriptCalls, 1);
      expect(g.fire.receivedScript, text);
      expect(g.files.snapshotReadCount, 1);
      expect(
        g.files.pageOffsets,
        isEmpty,
        reason: 'Pure snapshot pages never reopen a mutable head',
      );
      expect((await g.jobs.occurrences(job.id)).single.status, 'completed');
    },
  );

  test(
    'scheduled continuity preserves 2001 rows and missing state remains absent',
    () async {
      final g = graph();
      final first = await g.makeJob(false);
      final job = await g.jobs.update(
        first,
        const AgentScheduleJobsCompanion(continuity: Value(true)),
      );
      final text = List.generate(
        2001,
        (i) => 'controlled previous $i',
      ).join('\n');
      g.files.values['/home/cron/${job.jobUuid}/last-output.txt'] = text;
      await g.engine.runDue(trigger: ScheduleRunTrigger.manualRun);
      expect(g.fire.receivedPrompt, contains(text));
      expect(g.files.snapshotReadCount, 1);
      expect(g.files.pageOffsets, isEmpty);
    },
  );

  for (final noAgent in [true, false]) {
    test(
      'scheduled ${noAgent ? 'script' : 'state'} over 10000 lines refuses dispatch',
      () async {
        final g = graph();
        final first = await g.makeJob(noAgent);
        final job = noAgent
            ? first
            : await g.jobs.update(
                first,
                const AgentScheduleJobsCompanion(continuity: Value(true)),
              );
        final path = noAgent
            ? '/home/cron/script.js'
            : '/home/cron/${job.jobUuid}/last-output.txt';
        g.files.values[path] = List.generate(
          10001,
          (i) => 'controlled $i',
        ).join('\n');
        await g.engine.runDue(trigger: ScheduleRunTrigger.manualRun);
        expect(g.fire.scriptCalls + g.fire.agentCalls, 0);
        expect(g.files.pageOffsets, isEmpty);
        expect((await g.jobs.occurrences(job.id)).single.status, 'failed');
      },
    );
  }

  test(
    'scheduled source mutation during immutable capture refuses before script dispatch',
    () async {
      final g = graph();
      final text = List.generate(2001, (i) => '// controlled $i').join('\n');
      g.files.values['/home/cron/script.js'] = text;
      g.files.beforeSnapshot = (path) async {
        g.files.values[path.display] = '$text changed';
      };
      final job = await g.makeJob(true);
      await g.engine.runDue(trigger: ScheduleRunTrigger.manualRun);
      expect(g.fire.scriptCalls, 0);
      expect((await g.jobs.occurrences(job.id)).single.status, 'failed');
    },
  );

  test(
    'scheduled refused immutable extraction cannot credit source metadata alone',
    () async {
      final g = graph();
      g.files.values['/home/cron/script.js'] = List.generate(
        2001,
        (i) => '// controlled $i',
      ).join('\n');
      g.files.snapshotFailure = 'controlled_extraction_refused';
      final job = await g.makeJob(true);
      await g.engine.runDue(trigger: ScheduleRunTrigger.manualRun);
      expect(g.fire.scriptCalls, 0);
      expect((await g.jobs.occurrences(job.id)).single.status, 'failed');
    },
  );

  test(
    'scheduled Stop joins held source read and prevents script dispatch',
    () async {
      final g = graph();
      g.files.values['/home/cron/script.js'] = '// controlled source';
      final entered = Completer<void>();
      final gate = Completer<void>();
      g.files.beforeSnapshot = (_) async {
        entered.complete();
        await gate.future;
      };
      await g.makeJob(true);
      final firing = expectLater(
        g.engine.runDue(trigger: ScheduleRunTrigger.manualRun),
        throwsA(isA<AgentRunCancelledException>()),
      );
      await entered.future.timeout(const Duration(seconds: 3));
      var stopped = false;
      final stop = g.engine.stop().then((_) => stopped = true);
      try {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(stopped, false);
        expect(g.fire.scriptCalls, 0);
        await g.db.customSelect('SELECT 1').getSingle();
      } finally {
        gate.complete();
        await firing;
        await stop.timeout(const Duration(seconds: 3));
      }
      expect(stopped, true);
      expect(g.fire.scriptCalls, 0);
    },
  );
}
