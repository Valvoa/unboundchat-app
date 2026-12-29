// SPDX-License-Identifier: MIT
part of 'schedule_engine_test.dart';

void _registerScheduleDeletionTests(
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
  DriftScheduleEngine engine({
    Future<void> Function()? prepare,
    Future<void> Function()? register,
  }) {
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
      registerPlatform: register,
      runMetadata: (_) async {
        await prepare?.call();
        return {};
      },
    );
    addTearDown(value.stop);
    return value;
  }

  List<String> captureLogs() {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    return logs;
  }

  Future<ConversationRepositoryImpl> synced(AgentScheduleJob job) async {
    final g = graph();
    await (g.db.update(g.db.conversations)
          ..where((row) => row.id.equals(job.conversationId!)))
        .write(const ConversationsCompanion(syncId: Value('synced-chat')));
    return ConversationRepositoryImpl(g.db, SyncQueueManager(g.db));
  }

  for (final bulk in [false, true]) {
    test(
      'schedule deletion ${bulk ? 'bulk' : 'single'} fences synced jobs',
      () async {
        final g = graph();
        final job = await makeJob();
        final repo = await synced(job);
        final unrelated = await g.jobs.create(
          prompt: 'Unrelated',
          scheduleExpr: 'every 1h',
          scheduleKind: 'interval',
          timeZone: 'UTC',
          nextDueAt: now,
          conversationId: null,
        );
        await g.db
            .into(g.db.agentScheduleOccurrences)
            .insert(
              AgentScheduleOccurrencesCompanion.insert(
                jobId: job.id,
                dueAt: now.subtract(const Duration(hours: 1)),
                status: 'completed',
              ),
            );
        final history = await g.jobs.occurrences(job.id);
        if (bulk) {
          await repo.deleteAllConversations();
        } else {
          await repo.deleteConversation(job.conversationId!);
        }
        final tombstone = (await repo.getConversation(job.conversationId!))!;
        expect(tombstone.isDeleted, isTrue);
        expect(tombstone.pendingSync, isTrue);
        expect(tombstone.syncId, 'synced-chat');
        final retained = (await g.jobs.find(job.jobUuid))!;
        expect(retained.paused, isTrue);
        expect(retained.pausedReason, 'conversation_deleted');
        expect(retained.conversationId, isNull);
        expect(await g.jobs.occurrences(job.id), history);
        expect(await g.jobs.find(unrelated.jobUuid), unrelated);
        await engine().runDue(trigger: ScheduleRunTrigger.androidWorker);
        expect(g.fire.agentCalls, 1); // Only the independent job runs.
        expect(await g.jobs.occurrences(job.id), history);
        expect(
          (await g.jobs.occurrences(unrelated.id)).single.status,
          'completed',
        );
      },
    );
  }

  test('schedule deletion rolls back with the owning transaction', () async {
    final g = graph();
    final job = await makeJob();
    final repo = await synced(job);
    await expectLater(
      g.db.transaction(() async {
        await repo.deleteConversation(job.conversationId!);
        throw StateError('rollback');
      }),
      throwsStateError,
    );
    expect(
      (await repo.getConversation(job.conversationId!))!.isDeleted,
      isFalse,
    );
    expect(await g.jobs.find(job.jobUuid), job);
    expect(await g.db.select(g.db.syncQueue).get(), isEmpty);
  });

  for (final reclaimed in [false, true]) {
    test(
      'schedule deletion fences ${reclaimed ? 'reclaimed' : 'claimed'} dispatch',
      () async {
        final g = graph();
        final job = await makeJob();
        final repo = await synced(job);
        if (reclaimed) {
          await g.db
              .into(g.db.agentScheduleOccurrences)
              .insert(
                AgentScheduleOccurrencesCompanion.insert(
                  jobId: job.id,
                  dueAt: now,
                  status: 'due',
                ),
              );
        }
        final logs = captureLogs();
        var deleted = false;
        await engine(
          register: () async {
            if (deleted) return;
            deleted = true;
            await repo.deleteConversation(job.conversationId!);
          },
        ).runDue(trigger: ScheduleRunTrigger.androidWorker);
        expect(g.fire.agentCalls, 0);
        expect(g.fire.scriptCalls, 0);
        expect(await g.db.select(g.db.agentRuns).get(), isEmpty);
        expect(await g.db.select(g.db.agentSessions).get(), isEmpty);
        final occurrence = (await g.jobs.occurrences(job.id)).single;
        expect(occurrence.status, 'skipped');
        expect(occurrence.outcomeCode, 'conversation_deleted');
        expect(logs.join(), contains('reason=conversation_deleted'));
        expect(
          logs.join(),
          contains('event=agent.runtime_cron_fire.cancelled'),
        );
      },
    );
  }

  test('schedule deletion during preparation fences execution', () async {
    final g = graph();
    final job = await makeJob();
    final repo = await synced(job);
    final logs = captureLogs();
    await engine(
      prepare: () => repo.deleteConversation(job.conversationId!),
    ).runDue(trigger: ScheduleRunTrigger.appResume);
    expect(g.fire.agentCalls, 0);
    expect(g.fire.scriptCalls, 0);
    expect((await g.jobs.occurrences(job.id)).single.status, 'skipped');
    expect(logs.join(), contains('reason=conversation_deleted'));
    expect(logs.join(), contains('event=agent.runtime_cron_fire.cancelled'));
  });

  for (final script in [false, true]) {
    test(
      'schedule deletion during ${script ? 'script' : 'prompt'} loading fences dispatch',
      () async {
        final g = graph();
        final job = await makeJob();
        final repo = await synced(job);
        final path = script
            ? '/home/cron/script.js'
            : '/home/cron/${job.jobUuid}/last-output.txt';
        await g.jobs.update(
          job,
          AgentScheduleJobsCompanion(
            noAgent: Value(script),
            scriptPath: Value(script ? path : null),
            continuity: Value(!script),
          ),
        );
        g.files.values[path] = 'PRIVATE INPUT';
        g.files.beforeSnapshot = (_) =>
            repo.deleteConversation(job.conversationId!);
        final logs = captureLogs();
        await engine().runDue(trigger: ScheduleRunTrigger.androidWorker);
        expect(g.fire.agentCalls, 0);
        expect(g.fire.scriptCalls, 0);
        final occurrence = (await g.jobs.occurrences(job.id)).single;
        expect(occurrence.status, 'unknown');
        expect(occurrence.outcomeCode, 'conversation_deleted');
        expect(logs.join(), contains('reason=conversation_deleted'));
        expect(
          logs.join(),
          contains('event=agent.runtime_cron_fire.cancelled'),
        );
        expect(logs.join(), isNot(contains('PRIVATE INPUT')));
      },
    );
  }

  test('schedule deletion guard reloads live pause before execution', () async {
    final g = graph();
    final job = await makeJob();
    final logs = captureLogs();
    await engine(
      prepare: () async {
        await g.jobs.update(
          job,
          const AgentScheduleJobsCompanion(
            paused: Value(true),
            pausedReason: Value('user_paused'),
          ),
        );
      },
    ).runDue(trigger: ScheduleRunTrigger.appResume);
    expect(g.fire.agentCalls, 0);
    expect((await g.jobs.occurrences(job.id)).single.outcomeCode, 'job_paused');
    expect(logs.join(), contains('reason=job_paused'));
    expect(logs.join(), contains('event=agent.runtime_cron_fire.cancelled'));
  });

  test('schedule deletion cannot be overridden by a forced claim', () async {
    final g = graph();
    final job = await makeJob();
    final repo = await synced(job);
    await repo.deleteConversation(job.conversationId!);
    final logs = captureLogs();
    expect(
      await g.jobs.claim(
        job: job,
        dueAt: now,
        nextDueAt: now.add(const Duration(hours: 1)),
        trigger: 'manualRun',
        now: now,
        force: true,
      ),
      isNull,
    );
    expect(logs.join(), contains('reason=conversation_deleted'));
    expect(logs.join(), contains('event=agent.runtime_cron_fire.cancelled'));
  });

  for (final reclaim in [false, true]) {
    test(
      'schedule deletion checks legacy tombstone before ${reclaim ? 'reclaim' : 'claim'}',
      () async {
        final g = graph();
        final job = await makeJob();
        final id = await g.db
            .into(g.db.agentScheduleOccurrences)
            .insert(
              AgentScheduleOccurrencesCompanion.insert(
                jobId: job.id,
                dueAt: now.subtract(const Duration(minutes: 1)),
                status: 'due',
              ),
            );
        await (g.db.update(g.db.conversations)
              ..where((row) => row.id.equals(job.conversationId!)))
            .write(const ConversationsCompanion(isDeleted: Value(true)));
        final logs = captureLogs();
        if (reclaim) {
          final pending = await (g.db.select(
            g.db.agentScheduleOccurrences,
          )..where((row) => row.id.equals(id))).getSingle();
          expect(
            await g.jobs.reclaimUnstarted(
              pending,
              trigger: 'androidWorker',
              now: now,
            ),
            isNull,
          );
        } else {
          expect(
            await g.jobs.claim(
              job: job,
              dueAt: now,
              nextDueAt: now.add(const Duration(hours: 1)),
              trigger: 'manualRun',
              now: now,
              force: true,
            ),
            isNull,
          );
        }
        expect(logs.join(), contains('reason=conversation_deleted'));
        expect(
          logs.join(),
          contains('event=agent.runtime_cron_fire.cancelled'),
        );
      },
    );
  }

  for (final kind in ['answer', 'streaming', 'tool']) {
    test('schedule deletion refuses $kind insertion into tombstone', () async {
      final g = graph();
      final job = await makeJob();
      final repo = await synced(job);
      await repo.deleteConversation(job.conversationId!);
      final tombstone = await repo.getConversation(job.conversationId!);
      final queued = await g.db.select(g.db.syncQueue).get();
      final logs = captureLogs();
      final messages = MessageRepositoryImpl(g.db, SyncQueueManager(g.db));
      final message = kind == 'tool'
          ? await messages.createToolResultMessage(
              conversationId: job.conversationId!,
              content: 'PRIVATE RESULT',
              toolCallId: 'tool-call',
            )
          : await messages.createMessage(
              conversationId: job.conversationId!,
              content: 'PRIVATE RESULT',
              role: MessageRole.assistant,
              status: kind == 'streaming'
                  ? MessageStatus.streaming
                  : MessageStatus.sent,
            );
      expect(message, isNull);
      expect(await g.db.select(g.db.messages).get(), isEmpty);
      expect(await repo.getConversation(job.conversationId!), tombstone);
      expect(await g.db.select(g.db.syncQueue).get(), queued);
      expect(logs.join(), contains('event=chat.message_persistence.blocked'));
      expect(logs.join(), isNot(contains('PRIVATE RESULT')));
    });
  }
}
