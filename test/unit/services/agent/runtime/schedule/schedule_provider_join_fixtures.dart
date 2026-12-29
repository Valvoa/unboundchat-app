// SPDX-License-Identifier: MIT
part of 'schedule_paid_composition_regression_test.dart';

void _registerDispatchedScheduleProviderTests() {
  for (final replaceAccount in [false, true]) {
    for (final failLate in [false, true]) {
      test(
        'scheduled dispatched provider joins ${replaceAccount ? 'replacement' : 'Stop'}; late error=$failLate',
        () async {
          final db = createTestDatabase();
          addTearDown(db.close);
          final entered = Completer<void>();
          final held = Completer<void>();
          final provider = ScriptedModel([
            () async* {
              entered.complete();
              await held.future;
              yield const StreamingChunk(content: 'Synthetic late answer');
            },
          ]);
          final fixture = _HeldScheduleFixture(
            db,
            holdModelLookup: false,
            allowPaid: true,
            scriptedProvider: provider,
          );
          final job = await fixture.createJob();
          final scan = expectLater(
            fixture.engine.runDue(trigger: ScheduleRunTrigger.appResume),
            throwsA(
              anyOf(
                isA<AgentRunCancelledException>(),
                isA<LocalDataWorkAdmissionException>(),
              ),
            ),
          );
          await entered.future.timeout(const Duration(seconds: 3));
          final run = await fixture.registered.future;
          final entry = fixture.registry.bySyncId(run.syncId!)!;
          await fixture.browser.open(run.id);
          final siblingSession = await fixture.browser.open(999999);
          var drained = false;
          final draining =
              (replaceAccount
                      ? fixture.barrier.closeAndWait()
                      : fixture.engine.stop())
                  .then((_) => drained = true);
          await Future<void>.delayed(Duration.zero);
          expect(drained, isFalse);
          expect(fixture.registry.bySyncId(run.syncId!), same(entry));
          expect(fixture.admissions, 1);
          expect(fixture.dispatchedAdmissions, 1);
          expect(fixture.releasedAdmissions, 0);
          if (failLate) {
            held.completeError(
              StateError('Synthetic dispatched provider error'),
            );
          } else {
            held.complete();
          }
          await draining.timeout(const Duration(seconds: 3));
          await scan.timeout(const Duration(seconds: 3));
          await entry.completion.timeout(const Duration(seconds: 3));
          expect(fixture.registry.activeEntries, isEmpty);
          expect(provider.seen, hasLength(1));
          expect(fixture.releasedAdmissions, 0);
          expect(fixture.paidAdmission!.isDispatched, isTrue);
          expect(
            (await fixture.runs.getRun(run.id)).status,
            AgentRunStatus.cancelled,
          );
          expect(
            (await fixture.jobs.occurrences(job.id)).single.status,
            'unknown',
          );
          expect(await db.select(db.messages).get(), isEmpty);
          expect(fixture.contexts.lookup(run.id), isNull);
          expect(fixture.browser.closed, [run.id]);
          expect(fixture.browser.openRuns, {999999});
          expect(fixture.browser.engine.held, {siblingSession});
          if (!replaceAccount) await fixture.barrier.closeAndWait();
        },
      );
    }
  }
}
