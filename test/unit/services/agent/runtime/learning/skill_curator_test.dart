// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value, BooleanExpressionOperators;
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/learning/learning_coordinator_impl.dart';
import 'package:unboundchat/services/agent/runtime/learning/skill_curator.dart';

import 'learning_rig.dart';

final now = DateTime.utc(2026, 9, 28, 12);

Future<void> _age(
  LearningRig rig,
  String name, {
  int useCount = 0,
  DateTime? lastUsedAt,
  DateTime? createdAt,
  bool pinned = false,
  SkillState? state,
}) async {
  await (rig.db.update(
    rig.db.agentSkills,
  )..where((t) => t.name.equals(name))).write(
    AgentSkillsCompanion(
      useCount: Value(useCount),
      lastUsedAt: Value(lastUsedAt),
      lastViewedAt: const Value(null),
      lastPatchedAt: const Value(null),
      createdAt: Value(createdAt ?? now.subtract(const Duration(days: 90))),
      pinned: Value(pinned),
      state: state == null ? const Value.absent() : Value(state.name),
    ),
  );
}

Future<Map<String, SkillState>> _states(LearningRig rig) async {
  await rig.skills.refresh();
  return {
    for (final skill in await rig.skills.all(includeArchived: true))
      skill.name: skill.state,
  };
}

LearningCoordinatorImpl _withCuratorPrompt(LearningRig rig) =>
    LearningCoordinatorImpl(
      jobs: rig.jobs,
      sessions: rig.sessions,
      runs: rig.runs,
      models: rig.resolver,
      skills: rig.skills,
      memory: rig.memory,
      forks: rig.buildCoordinator().forks,
      texts: rig.texts,
      settings: () => rig.settings,
      authority: () async => rig.authority,
      curatorSchedule: rig.schedule,
      curatorPrompt: (UnifiedModel model) async => FrozenPrompt(
        systemPrompt: 'Curator system prompt',
        stableChars: 10,
        toolSchemas: const [],
        surface: (await rig.registry.build(_curatorRequest(rig))).toManifest(),
        inputsFingerprint: 'curator',
        modelKey: model.uniqueKey,
        frozenAt: now,
      ),
    );

/// The rig stamps live turns with the real clock, so a fixed test date can
/// fall inside the two-hour idle window and silently block the curator.
Future<DateTime> _dayAfterLastLiveTurn(LearningRig rig) async =>
    (await rig.jobs.lastLiveTurnAt())!.add(const Duration(days: 1));

void main() {
  test('14/30-day transitions; pinned and non-agent skills exempt; nothing '
      'is deleted', () async {
    final rig = await LearningRig.create();
    for (final name in [
      'fresh-unused',
      'idle-15',
      'idle-31',
      'pinned-old',
      'stale-used',
      'never-used-old',
    ]) {
      await rig.seedSkill(name);
    }
    await rig.seedSkill('user-old', provenance: SkillProvenance.user);
    await rig.seedSkill('bundled-old', provenance: SkillProvenance.bundled);
    await _age(
      rig,
      'fresh-unused',
      createdAt: now.subtract(const Duration(days: 3)),
    );
    await _age(
      rig,
      'idle-15',
      useCount: 2,
      lastUsedAt: now.subtract(const Duration(days: 15)),
    );
    await _age(
      rig,
      'idle-31',
      useCount: 2,
      lastUsedAt: now.subtract(const Duration(days: 31)),
    );
    await _age(
      rig,
      'pinned-old',
      useCount: 1,
      lastUsedAt: now.subtract(const Duration(days: 60)),
      pinned: true,
    );
    await _age(
      rig,
      'stale-used',
      useCount: 4,
      lastUsedAt: now.subtract(const Duration(days: 1)),
      state: SkillState.stale,
    );
    await _age(
      rig,
      'never-used-old',
      createdAt: now.subtract(const Duration(days: 40)),
    );
    await _age(
      rig,
      'user-old',
      useCount: 1,
      lastUsedAt: now.subtract(const Duration(days: 60)),
    );
    await _age(
      rig,
      'bundled-old',
      useCount: 1,
      lastUsedAt: now.subtract(const Duration(days: 60)),
    );
    await rig.skills.refresh();
    final before = (await rig.db.select(rig.db.agentSkills).get()).length;

    final counts = await applyCuratorTransitions(skills: rig.skills, now: now);

    expect(await _states(rig), {
      'fresh-unused': SkillState.active,
      'idle-15': SkillState.stale,
      'idle-31': SkillState.archived,
      'pinned-old': SkillState.active,
      'stale-used': SkillState.active,
      'never-used-old': SkillState.archived,
      'user-old': SkillState.active,
      'bundled-old': SkillState.active,
    });
    expect(counts.checked, 6);
    expect(counts.markedStale, 1);
    expect(counts.archived, 2);
    expect(counts.reactivated, 1);
    final rows = await rig.db.select(rig.db.agentSkills).get();
    expect(rows, hasLength(before));
    expect(rows.where((row) => row.isDeleted), isEmpty);
  });

  test(
    'the curator waits for its first interval, a week and 2 h idle',
    () async {
      final rig = await LearningRig.create();
      await rig.seedSkill('idle-15');
      await _age(
        rig,
        'idle-15',
        useCount: 1,
        lastUsedAt: now.subtract(const Duration(days: 15)),
      );
      final coordinator = rig.coordinator;

      await coordinator.maybeRunCurator(now: now);
      expect(rig.schedule.last, now, reason: 'first observation only seeds');
      expect(await rig.allJobs(), isEmpty);

      await coordinator.maybeRunCurator(now: now.add(const Duration(days: 6)));
      expect(await rig.allJobs(), isEmpty);

      // A live turn one hour before the due time keeps the curator waiting.
      rig.model.live.add((_) => text('Answer.'));
      final parent = await rig.liveTurn('Hi');
      final due = now.add(const Duration(days: 8));
      final idle = LearningCoordinatorImpl(
        jobs: rig.jobs,
        sessions: rig.sessions,
        runs: rig.runs,
        models: rig.resolver,
        skills: rig.skills,
        memory: rig.memory,
        forks: coordinator.forks,
        texts: rig.texts,
        settings: () => rig.settings,
        authority: () async => rig.authority,
        curatorSchedule: rig.schedule,
        clock: () => due.subtract(const Duration(hours: 1)),
      );
      await idle.onTurnFinished(
        turn: parent.scope,
        outcome: parent.outcome,
        prompt: parent.prompt,
      );
      await idle.maybeRunCurator(now: due);
      expect(await rig.allJobs(), isEmpty);

      await idle.maybeRunCurator(now: due.add(const Duration(hours: 2)));
      final job = (await rig.allJobs()).single;
      expect(job.kind, 'curatorDeterministic');
      expect(job.status, 'completed');
      expect(rig.schedule.last, due.add(const Duration(hours: 2)));
      expect((await _states(rig))['idle-15'], SkillState.stale);
      final receipt = (await idle.watchCuratorReceipts().first).single;
      final action = receipt.actions.single;
      expect(action.kind, LearningActionKind.skillMarkedStale);

      await idle.undo(receipt, action);
      expect((await _states(rig))['idle-15'], SkillState.active);
      final restored = await rig.db.select(rig.db.agentSkills).getSingle();
      final stateVersion =
          await (rig.db.select(rig.db.agentSkillVersions)..where(
                (row) =>
                    row.skillId.equals(restored.id) &
                    row.versionNumber.equals(restored.currentVersion),
              ))
              .getSingle();
      expect(stateVersion.reason, 'user_edit');
      expect(stateVersion.actor, 'user');

      final captured = await rig.skills.snapshotForScope();
      await captured.setPinned('idle-15', true);
      final pinned = await rig.db.select(rig.db.agentSkills).getSingle();
      expect(pinned.pinned, isTrue);
      expect(pinned.currentVersion, restored.currentVersion + 1);
      final pinVersion =
          await (rig.db.select(rig.db.agentSkillVersions)..where(
                (row) =>
                    row.skillId.equals(pinned.id) &
                    row.versionNumber.equals(pinned.currentVersion),
              ))
              .getSingle();
      expect(pinVersion.reason, 'user_edit');
      expect(pinVersion.actor, 'user');
    },
  );

  for (final sameState in [false, true]) {
    test(
      'old curator undo conflicts after later user edit: sameState=$sameState',
      () async {
        final rig = await LearningRig.create();
        await rig.seedSkill('idle-skill');
        await _age(
          rig,
          'idle-skill',
          useCount: 1,
          lastUsedAt: now.subtract(const Duration(days: 15)),
        );
        rig.schedule.last = now.subtract(curatorInterval);
        await rig.coordinator.maybeRunCurator(now: now);
        final receipt =
            (await rig.coordinator.watchCuratorReceipts().first).single;
        final action = receipt.actions.single;
        final current = rig.skills;
        await current.setState('idle-skill', SkillState.archived);
        if (sameState) await current.setState('idle-skill', SkillState.stale);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        await expectLater(
          rig.coordinator.undo(receipt, action),
          throwsA(
            isA<LearningActionException>().having(
              (e) => e.errorCode,
              'errorCode',
              AppErrorCode.agentLearningUndoConflict,
            ),
          ),
        );
        expect(
          (await _states(rig))['idle-skill'],
          sameState ? SkillState.stale : SkillState.archived,
        );
        expect(
          (await rig.coordinator.watchCuratorReceipts().first).single.actions,
          hasLength(1),
          reason: 'conflict must not resolve the receipt',
        );
        expect(
          logs.join('\n'),
          contains('agent.runtime_learning_undo.blocked'),
        );
      },
    );
  }

  test('archive undo restores the stale state captured by the curator', () async {
    final rig = await LearningRig.create();
    await rig.seedSkill('idle-skill');
    await _age(
      rig,
      'idle-skill',
      state: SkillState.stale,
      useCount: 1,
      lastUsedAt: now.subtract(const Duration(days: 31)),
    );
    rig.schedule.last = now.subtract(curatorInterval);
    await rig.coordinator.maybeRunCurator(now: now);
    final receipt = (await rig.coordinator.watchCuratorReceipts().first).single;
    // Decode the persisted receipt through a fresh coordinator, as after restart.
    final coordinator = rig.buildCoordinator();
    await coordinator.undo(receipt, receipt.actions.single);
    expect((await _states(rig))['idle-skill'], SkillState.stale);
    expect(
      (await coordinator.watchCuratorReceipts().first).single.actions,
      isEmpty,
    );
  });

  test('legacy curator receipts without transition proof conflict', () async {
    final rig = await LearningRig.create();
    await rig.seedSkill('idle-skill');
    await _age(rig, 'idle-skill', state: SkillState.stale);
    const action = LearningAction(
      kind: LearningActionKind.skillMarkedStale,
      skillName: 'idle-skill',
      label: 'Legacy fixture',
    );
    await rig.jobs.insertPending(
      kind: 'curatorDeterministic',
      status: 'completed',
      result: {
        'actions': [action.toJson()],
      },
    );
    final receipt = (await rig.coordinator.watchCuratorReceipts().first).single;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await expectLater(
      rig.coordinator.undo(receipt, receipt.actions.single),
      throwsA(
        isA<LearningActionException>().having(
          (e) => e.errorCode,
          'errorCode',
          AppErrorCode.agentLearningUndoConflict,
        ),
      ),
    );
    expect((await _states(rig))['idle-skill'], SkillState.stale);
    expect(logs.join('\n'), contains('agent.runtime_learning_undo.blocked'));
    expect(logs.join('\n'), contains('errorCode=agent_learning_undo_conflict'));
  });

  test('curator transition and receipt commit atomically', () async {
    final rig = await LearningRig.create();
    await rig.seedSkill('idle-skill');
    await _age(
      rig,
      'idle-skill',
      useCount: 1,
      lastUsedAt: now.subtract(const Duration(days: 15)),
    );
    await rig.db.customStatement("""
      CREATE TRIGGER refuse_curator_receipt BEFORE UPDATE ON agent_learning_jobs
      WHEN NEW.result_json IS NOT NULL
      BEGIN SELECT RAISE(ABORT, 'controlled receipt refusal'); END
    """);
    rig.schedule.last = now.subtract(curatorInterval);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await rig.coordinator.maybeRunCurator(now: now);
    expect((await _states(rig))['idle-skill'], SkillState.active);
    expect((await rig.onlyJob()).status, 'failed');
    expect(await rig.skills.versions('idle-skill'), hasLength(1));
    expect(logs.join('\n'), contains('agent.runtime_curator_run.failed'));
  });

  test('the LLM consolidation pass is off by default', () async {
    final rig = await LearningRig.create();
    expect(const AgentRuntimeSettings().curatorLlmPassEnabled, isFalse);
    await rig.seedSkill('some-skill');
    rig.model.live.add((_) => text('Answer.'));
    await rig.liveTurn('Hi');
    final runAt = await _dayAfterLastLiveTurn(rig);
    rig.schedule.last = runAt.subtract(const Duration(days: 31));
    final coordinator = _withCuratorPrompt(rig);

    await coordinator.maybeRunCurator(now: runAt);
    await coordinator.idle();

    expect((await rig.allJobs()).map((job) => job.kind), [
      'curatorDeterministic',
    ]);
    expect(rig.model.requests, hasLength(1), reason: 'only the live turn');
  });

  test(
    'when enabled, the LLM pass runs the curator prompt on the last model',
    () async {
      final rig = await LearningRig.create();
      rig.settings = const AgentRuntimeSettings(curatorLlmPassEnabled: true);
      await rig.seedSkill('some-skill');
      rig.model.live.add((_) => text('Answer.'));
      await rig.liveTurn('Hi');
      final runAt = await _dayAfterLastLiveTurn(rig);
      rig.schedule.last = runAt.subtract(const Duration(days: 31));
      final coordinator = _withCuratorPrompt(rig);
      rig.model.live.add((_) => text('No consolidation needed.'));

      await coordinator.maybeRunCurator(now: runAt);
      await coordinator.idle();

      final kinds = {
        for (final job in await rig.allJobs()) job.kind: job.status,
      };
      expect(kinds, {
        'curatorDeterministic': 'completed',
        'curatorLlm': 'completed',
      });
      final request = rig.model.requests.last;
      expect(request.modelId, rigModel.id);
      expect(request.system, 'Curator system prompt');
      expect(
        request.lastUser,
        startsWith(
          "You are running as UnboundChat's background skill CURATOR.",
        ),
      );
      expect(
        request.lastUser,
        contains('Agent-created skills (1):\n\n- some-skill'),
      );
      final run = (await rig.db.select(rig.db.agentRuns).get()).last;
      expect(run.runType, 'agent_v2_curator');
    },
  );
}

ToolSurfaceRequest _curatorRequest(LearningRig rig) => ToolSurfaceRequest(
  kind: TurnKind.curator,
  conversationId: null,
  projectId: null,
  model: rigModel,
  modelProfile: rig.resolver.profileFor(rigModel),
  privateChat: false,
  memoryEnabled: false,
  userProfileEnabled: false,
  grantedSshTargets: const [],
  mcpServers: const [],
  connectorAccountsLinked: false,
  platform: TargetPlatform.android,
);
