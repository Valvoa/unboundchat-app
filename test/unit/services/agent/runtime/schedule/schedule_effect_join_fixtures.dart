// SPDX-License-Identifier: MIT
part of 'schedule_engine_test.dart';

void _registerScheduleEffectJoinTests() {
  for (final failLate in [false, true]) {
    test(
      'native schedule registration is joined on Stop; late error=$failLate',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final now = DateTime.utc(2026, 9, 28, 12);
        final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
        final entered = Completer<void>();
        final held = Completer<void>();
        var nativeCalls = 0;
        final engine = DriftScheduleEngine(
          authority: ScheduleRunAuthority(
            privacyPolicy: runtimePrivacyPolicyFixture,
            identity: db.localDataIdentity,
            barrier: barrier,
            generation: barrier.captureGeneration(db.localDataIdentity),
            beginTransfer: () => null,
          ),
          registerOwner: (_, _, _) {},
          database: db,
          jobs: AgentScheduleJobRepository(db, clock: () => now),
          sessions: DriftSessionStore(db),
          runs: AgentRunRepository(db),
          messages: MessageRepositoryImpl(db),
          files: _Files(),
          fire: _Fire(),
          notifier: _Notifier(),
          timeZone: () => 'Europe/Zagreb',
          clock: () => now,
          registerPlatform: () async {
            nativeCalls++;
            entered.complete();
            await held.future;
          },
        );
        final start = expectLater(
          engine.start(),
          throwsA(isA<AgentRunCancelledException>()),
        );
        await entered.future.timeout(const Duration(seconds: 3));
        var stopped = false;
        final stopping = engine.stop().then((_) => stopped = true);
        await Future<void>.delayed(Duration.zero);
        expect(stopped, isFalse);
        if (failLate) {
          held.completeError(StateError('Synthetic native registration error'));
        } else {
          held.complete();
        }
        await stopping.timeout(const Duration(seconds: 3));
        await start.timeout(const Duration(seconds: 3));
        expect(stopped, isTrue);
        expect(nativeCalls, 1);
        expect(await db.select(db.agentScheduleOccurrences).get(), isEmpty);
      },
    );
  }

  test(
    'partition replacement joins already-dispatched schedule notification',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final now = DateTime.utc(2026, 9, 28, 12);
      final chat = (await insertTestConversation(db)).id;
      final jobs = AgentScheduleJobRepository(db, clock: () => now);
      final job = await jobs.create(
        prompt: 'Synthetic delivery',
        scheduleExpr: 'every 1h',
        scheduleKind: 'interval',
        timeZone: 'Europe/Zagreb',
        nextDueAt: now,
        conversationId: chat,
      );
      final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
      final notifier = _Notifier();
      final held = Completer<void>();
      notifier.held = held.future;
      final engine = DriftScheduleEngine(
        authority: ScheduleRunAuthority(
          privacyPolicy: runtimePrivacyPolicyFixture,
          identity: db.localDataIdentity,
          barrier: barrier,
          generation: barrier.captureGeneration(db.localDataIdentity),
          beginTransfer: () => null,
        ),
        registerOwner: (_, _, _) {},
        database: db,
        jobs: jobs,
        sessions: DriftSessionStore(db),
        runs: AgentRunRepository(db),
        messages: MessageRepositoryImpl(db),
        files: _Files(),
        fire: _Fire(),
        notifier: notifier,
        timeZone: () => 'Europe/Zagreb',
        clock: () => now,
      );
      final remove = barrier.addCloseHook(engine.stop);
      addTearDown(remove);
      final fire = expectLater(
        engine.runDue(trigger: ScheduleRunTrigger.foregroundTick),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      await notifier.entered.future.timeout(const Duration(seconds: 3));
      final committed = (await jobs.occurrences(job.id)).single;
      expect(committed.status, 'completed');
      expect(committed.deliveredMessageId, isNotNull);
      var closed = false;
      final closing = barrier.closeAndWait().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(
        () => barrier.open(LocalDataIdentity.authenticated('synthetic-b')),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      held.complete();
      await fire.timeout(const Duration(seconds: 3));
      await closing.timeout(const Duration(seconds: 3));
      barrier.open(LocalDataIdentity.authenticated('synthetic-b'));
      expect(notifier.count, 1);
      expect((await jobs.occurrences(job.id)).single.status, 'completed');
      expect(await db.select(db.messages).get(), hasLength(1));
    },
  );
}
