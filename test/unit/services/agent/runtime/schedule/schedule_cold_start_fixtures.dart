// SPDX-License-Identifier: MIT
part of 'schedule_engine_test.dart';

void _registerScheduleColdStartTests() {
  for (final replaceGraph in [false, true]) {
    test(
      'cold start with concurrent headless trigger runs due job once; replacement=$replaceGraph',
      () async {
        SharedPreferences.setMockInitialValues({});
        FlutterSecureStorage.setMockInitialValues({});
        final db = createTestDatabase();
        addTearDown(db.close);
        final now = DateTime.utc(2026, 10, 17);
        final chat = (await insertTestConversation(db)).id;
        final jobs = AgentScheduleJobRepository(db, clock: () => now);
        final job = await jobs.create(
          prompt: 'Synthetic scheduled reply',
          scheduleExpr: '2026-10-17T00:00:00Z',
          scheduleKind: 'once',
          timeZone: 'UTC',
          nextDueAt: now,
          repeatRemaining: 1,
          conversationId: chat,
        );
        final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
        final fire = _Fire();
        final notifier = _Notifier();
        DriftScheduleEngine graph() => DriftScheduleEngine(
          authority: ScheduleRunAuthority(
            privacyPolicy: runtimePrivacyPolicyFixture,
            identity: db.localDataIdentity,
            barrier: barrier,
            generation: barrier.graphGeneration,
            beginTransfer: () => null,
          ),
          registerOwner: (_, _, _) {},
          database: db,
          jobs: jobs,
          sessions: DriftSessionStore(db),
          runs: AgentRunRepository(db),
          messages: MessageRepositoryImpl(db),
          files: _Files(),
          fire: fire,
          notifier: notifier,
          timeZone: () => 'UTC',
          clock: () => now,
        );
        var foreground = graph();
        final remove = barrier.addCloseHook(foreground.stop);
        addTearDown(remove);
        AsyncValue<ScheduleEngine> initial = AsyncData(foreground);
        if (replaceGraph) {
          await barrier.closeAndWait();
          barrier.open(db.localDataIdentity);
          expect(
            foreground.authority.requireCurrent,
            throwsA(isA<LocalDataWorkAdmissionException>()),
          );
          initial = AsyncError(
            const LocalDataWorkAdmissionException(),
            StackTrace.current,
          );
        }
        final foregroundContainer = ProviderContainer(
          retry: (count, error) => null,
          overrides: [runtimeScheduleGraphProvider.overrideWithValue(initial)],
        );
        addTearDown(foregroundContainer.dispose);
        final resolving = foregroundContainer.read(
          runtimeScheduleEngineProvider.future,
        );
        final current = await resolving;
        if (replaceGraph) {
          await expectLater(
            current.runDue(trigger: ScheduleRunTrigger.appResume),
            throwsA(
              predicate<Object>(
                (error) =>
                    scheduleUnderlyingError(error)
                        is LocalDataWorkAdmissionException,
              ),
            ),
          );
          // A refused graph must not consume the one-shot occurrence.
          expect(await jobs.occurrences(job.id), isEmpty);
          expect((await jobs.find(job.jobUuid))!.repeatRemaining, 1);
          foreground = graph();
          foregroundContainer.updateOverrides([
            runtimeScheduleGraphProvider.overrideWithValue(
              AsyncData<ScheduleEngine>(foreground),
            ),
          ]);
          await foregroundContainer.pump();
        }
        final headless = graph();
        addTearDown(headless.stop);
        final container = createAgentScheduleHeadlessContainer(
          overrides: [
            runtimeScheduleGraphProvider.overrideWith((ref) async => headless),
          ],
        );
        addTearDown(container.dispose);
        Future<void> wake() => runAgentScheduleHeadless(
          container,
          trigger: ScheduleRunTrigger.androidWorker,
        );
        await Future.wait([current.start(), wake()]);
        await current.runDue(trigger: ScheduleRunTrigger.appResume);
        await wake();
        expect(fire.agentCalls, 1);
        expect(notifier.count, 1);
        expect((await db.select(db.messages).get()), hasLength(1));
        final rows = await jobs.occurrences(job.id);
        expect(rows, hasLength(1));
        expect(rows.single.status, 'completed');
        expect((await jobs.find(job.jobUuid))!.nextDueAt, isNull);
        await current.stop();
      },
    );
  }
}

void _registerUnstartedClaimRecoveryTests() {
  for (final replaceOwner in [false, true]) {
    test(
      'next cold wake runs unstarted claim once after ${replaceOwner ? 'owner replacement' : 'Stop'}',
      () async {
        SharedPreferences.setMockInitialValues({});
        FlutterSecureStorage.setMockInitialValues({});
        final db = createTestDatabase();
        addTearDown(db.close);
        final now = DateTime.utc(2026, 10, 17);
        final chat = (await insertTestConversation(db)).id;
        final jobs = AgentScheduleJobRepository(db, clock: () => now);
        final job = await jobs.create(
          prompt: 'Synthetic one-shot reply',
          scheduleExpr: '2026-10-17T00:00:00Z',
          scheduleKind: 'once',
          timeZone: 'UTC',
          nextDueAt: now,
          repeatRemaining: 1,
          conversationId: chat,
        );
        final barrier = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
        final fire = _Fire();
        final notifier = _Notifier();
        DriftScheduleEngine graph({Future<void> Function()? register}) =>
            DriftScheduleEngine(
              authority: ScheduleRunAuthority(
                privacyPolicy: runtimePrivacyPolicyFixture,
                identity: db.localDataIdentity,
                barrier: barrier,
                generation: barrier.graphGeneration,
                beginTransfer: () => null,
              ),
              registerOwner: (_, _, _) {},
              database: db,
              jobs: jobs,
              sessions: DriftSessionStore(db),
              runs: AgentRunRepository(db),
              messages: MessageRepositoryImpl(db),
              files: _Files(),
              fire: fire,
              notifier: notifier,
              timeZone: () => 'UTC',
              clock: () => now,
              registerPlatform: register,
            );
        final entered = Completer<void>();
        final release = Completer<void>();
        final original = graph(
          register: () async {
            entered.complete();
            await release.future;
          },
        );
        final remove = barrier.addCloseHook(original.stop);
        addTearDown(remove);
        final scan = expectLater(
          original.runDue(trigger: ScheduleRunTrigger.androidWorker),
          throwsA(
            anyOf(
              isA<LocalDataWorkAdmissionException>(),
              isA<AgentRunCancelledException>(),
            ),
          ),
        );
        await entered.future;
        final stopping = replaceOwner
            ? barrier.closeAndWait()
            : original.stop();
        release.complete();
        await scan;
        await stopping;
        if (replaceOwner) barrier.open(db.localDataIdentity);
        expect(fire.agentCalls, 0);
        expect((await jobs.find(job.jobUuid))!.nextDueAt, isNull);
        expect((await jobs.find(job.jobUuid))!.repeatRemaining, 0);
        final foreground = graph();
        final headless = graph();
        addTearDown(foreground.stop);
        addTearDown(headless.stop);
        await Future.wait([
          foreground.start(),
          headless.runDue(trigger: ScheduleRunTrigger.androidWorker),
        ]);
        await foreground.runDue(trigger: ScheduleRunTrigger.appResume);
        await headless.runDue(trigger: ScheduleRunTrigger.androidWorker);
        expect(fire.agentCalls, 1);
        expect(notifier.count, 1);
        expect(await db.select(db.messages).get(), hasLength(1));
        final rows = await jobs.occurrences(job.id);
        expect(rows, hasLength(1));
        expect(rows.single.status, 'completed');
        expect((await jobs.find(job.jobUuid))!.repeatRemaining, 0);
      },
    );
  }
}
