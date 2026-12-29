// SPDX-License-Identifier: MIT
part of 'schedule_paid_composition_regression_test.dart';

class _InspectSurfaceLoop extends _EndingLoop {
  _InspectSurfaceLoop() : super(TurnStopReason.cancelled);
  late ToolSurface surface;
  RuntimeTurnScope? scope;
  @override
  TurnHandle start(TurnRequest request) {
    surface = request.scope.surface;
    scope = request.scope;
    return super.start(request);
  }
}

void _registerToolsetRegressions() {
  for (final removed in [false, true]) {
    test(
      'scheduled skill catalog shares lookup scope; tombstoned=$removed',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final repository = DriftSkillRepository(db);
        await repository.importPackage(
          SkillPackage.fromSkillMd(
            '---\nname: example\ndescription: Test\n---\nBody',
          ),
          provenance: SkillProvenance.agent,
        );
        final loop = _InspectSurfaceLoop();
        final fixture = _HeldScheduleFixture(
          db,
          holdModelLookup: false,
          toolsEnabled: true,
          turnLoop: loop,
        );
        final job = await fixture.createJob();
        await fixture.jobs.update(
          job,
          const AgentScheduleJobsCompanion(skillsJson: Value('["example"]')),
        );
        if (removed) {
          await db.customStatement(
            "UPDATE agent_skills SET is_deleted = 1 WHERE name = 'example'",
          );
        }
        await fixture.engine.runDue(trigger: ScheduleRunTrigger.appResume);
        if (removed) {
          expect(loop.scope, isNull);
          final occurrence = (await fixture.jobs.occurrences(job.id)).single;
          expect(occurrence.status, 'blocked');
          expect(occurrence.outcomeCode, 'skill_unavailable');
        } else {
          final scope = loop.scope!;
          expect(scope.kind, TurnKind.scheduled);
          expect(scope.projectId, isNull);
          final source = scope.skillRepository!;
          final index = await source.index(
            availableTools: scope.surface.modelVisibleToolNames,
          );
          expect(
            index.values.expand((e) => e).map((e) => e.name),
            contains('example'),
          );
          for (final entry in index.values.expand((e) => e)) {
            expect(source.getPackage(entry.name), isNotNull);
          }
        }
        await fixture.barrier.closeAndWait();
      },
    );
  }
  for (final restrictions in [null, '[]', '["web"]']) {
    test('scheduled surface dispatch honors toolsets $restrictions', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final loop = _InspectSurfaceLoop();
      final f = _HeldScheduleFixture(
        db,
        holdModelLookup: false,
        toolsEnabled: true,
        turnLoop: loop,
      );
      final job = await f.createJob();
      await f.jobs.update(
        job,
        AgentScheduleJobsCompanion(enabledToolsetsJson: Value(restrictions)),
      );
      await f.engine.runDue(trigger: ScheduleRunTrigger.appResume);
      expect(loop.surface.dispatchAllowed('web_search'), isTrue);
      expect(
        loop.surface.dispatchAllowed('read_file'),
        restrictions != '["web"]',
      );
      await f.barrier.closeAndWait();
    });
  }
}
