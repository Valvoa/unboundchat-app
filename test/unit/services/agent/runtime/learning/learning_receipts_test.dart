// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/services/agent/runtime/learning/learning_coordinator_impl.dart';

import 'learning_rig.dart';

Future<LearningReceipt> _receipt(LearningRig rig) async =>
    (await rig.coordinator.watchReceipts(rig.conversationId).first).single;

Future<void> _review(
  LearningRig rig, {
  bool memory = false,
  bool skills = false,
}) async {
  rig.model.live.add((_) => text('Answer.'));
  final parent = await rig.liveTurn('Please help.');
  await rig.coordinator.onTurnFinished(
    turn: parent.scope,
    outcome: parent.withTriggers(memory: memory, skills: skills),
    prompt: parent.prompt,
  );
  await rig.coordinator.idle();
  // Reviews commit through their immutable bound skill view. Load a fresh
  // repository view before checking the durable result of that commit.
  await rig.skills.refresh();
}

void main() {
  test(
    'a skill patch leaves a receipt whose undo rolls the skill back',
    () async {
      final rig = await LearningRig.create();
      await rig.seedSkill('web-research');
      rig.model.review
        ..add((_) => toolCall('skill_view', {'name': 'web-research'}))
        ..add(
          (_) => toolCall('skill_manage', {
            'operations': [
              {
                'action': 'patch',
                'name': 'web-research',
                'old_string': 'Cite sources at the end of the answer.',
                'new_string': 'Cite each source inline.',
              },
            ],
          }),
        )
        ..add((_) => text('Updated the skill.'));
      await _review(rig, skills: true);

      final receipt = await _receipt(rig);
      expect(receipt.status, 'completed');
      final action = receipt.actions.single;
      expect(action.kind, LearningActionKind.skillPatched);
      expect(action.skillName, 'web-research');
      expect(action.versionNumber, 2);
      expect(action.label, 'Updated skill: web-research');
      final reviewVersion = (await rig.skills.versions('web-research')).first;
      expect(reviewVersion.reason, 'background_review');
      expect(reviewVersion.learningJobId, (await rig.onlyJob()).id);
      // Review commits through its immutable scoped view; inspect the current
      // owning SQL store rather than the original pre-turn planner cache.
      await rig.skills.refresh();
      expect(
        rig.skills.getPackage('web-research')!.body,
        contains('Cite each source inline.'),
      );

      await rig.coordinator.undo(receipt, action);
      await rig.skills.refresh();
      expect(
        rig.skills.getPackage('web-research')!.body,
        contains('Cite sources at the end of the answer.'),
      );
      expect(
        (await rig.skills.versions('web-research')).first.reason,
        'rollback',
      );
      expect((await _receipt(rig)).actions, isEmpty);
    },
  );

  test('undoing a skill the review created archives it, never deletes', () async {
    final rig = await LearningRig.create();
    rig.model.review
      ..add(
        (_) => toolCall('skill_manage', {
          'operations': [
            {
              'action': 'create',
              'name': 'trip-planning',
              'content':
                  '---\nname: trip-planning\ndescription: Use when planning trips.\n---\n\n# Trips\n\nBook trains first.\n',
            },
          ],
        }),
      )
      ..add((_) => text('Created.'));
    await _review(rig, skills: true);

    final receipt = await _receipt(rig);
    final action = receipt.actions.single;
    expect(action.kind, LearningActionKind.skillCreated);
    expect(action.label, 'Created skill: trip-planning');
    await rig.skills.refresh();
    expect(
      rig.skills.getPackage('trip-planning')!.provenance,
      SkillProvenance.agent,
    );

    await rig.coordinator.undo(receipt, action);
    await rig.skills.refresh();
    expect(rig.skills.getPackage('trip-planning')!.state, SkillState.archived);
    final rows = await rig.db.select(rig.db.agentSkills).get();
    expect(rows.where((row) => row.isDeleted), isEmpty);
  });

  test('a review may not patch a user-owned skill', () async {
    final rig = await LearningRig.create();
    await rig.seedSkill('my-notes', provenance: SkillProvenance.user);
    rig.model.review
      ..add((_) => toolCall('skill_view', {'name': 'my-notes'}))
      ..add(
        (_) => toolCall('skill_manage', {
          'operations': [
            {
              'action': 'patch',
              'name': 'my-notes',
              'old_string': 'Cite sources at the end of the answer.',
              'new_string': 'Changed.',
            },
          ],
        }),
      )
      ..add((_) => text('Nothing to save.'));
    await _review(rig, skills: true);

    expect((await _receipt(rig)).actions, isEmpty);
    expect(
      rig.skills.getPackage('my-notes')!.body,
      contains('Cite sources at the end of the answer.'),
    );
  });

  test(
    'failed memory commit cannot supply a later receipt undo token',
    () async {
      final rig = await LearningRig.create();
      await rig.db.customStatement('''
      CREATE TRIGGER fail_first_memory BEFORE INSERT ON agent_memories
      WHEN NEW.summary = 'Failed A'
      BEGIN SELECT RAISE(ABORT, 'private memory sentinel'); END
    ''');
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      rig.model.review
        ..add(
          (_) => toolCall('memory', {
            'action': 'add',
            'target': 'memory',
            'content': 'Failed A',
          }, id: 'failed-memory'),
        )
        ..add(
          (_) => toolCall('memory', {
            'action': 'add',
            'target': 'memory',
            'content': 'Committed B',
          }, id: 'committed-memory'),
        )
        ..add((_) => text('Saved.'));
      await _review(rig, memory: true);
      expect((await rig.memory.loadState()).memoryEntries, ['Committed B']);
      final receipt = await _receipt(rig);
      final action = receipt.actions.single;
      final undo = MemoryUndoToken.fromJson(action.memoryUndoJson!);
      expect(undo.before, isEmpty);
      expect(undo.after, ['Committed B']);
      expect(lines.join('\n'), contains('agent.orchestrator_run.degraded'));
      expect(lines.join('\n'), contains('errorCode=storage_failed'));
      expect(lines.join('\n'), isNot(contains('private memory sentinel')));
      await rig.coordinator.undo(receipt, action);
      expect((await rig.memory.loadState()).memoryEntries, isEmpty);
    },
  );

  test(
    'reused provider IDs retain each confirmed memory transaction',
    () async {
      final rig = await LearningRig.create();
      for (final fact in ['First fact', 'Second fact']) {
        rig.model.review.add(
          (_) => toolCall('memory', {
            'action': 'add',
            'target': 'memory',
            'content': fact,
          }, id: 'reused'),
        );
      }
      rig.model.review.add((_) => text('Saved.'));
      await _review(rig, memory: true);
      final receipt = await _receipt(rig);
      final action = receipt.actions.single;
      final undo = MemoryUndoToken.fromJson(action.memoryUndoJson!);
      expect(undo.before, isEmpty);
      expect(undo.after, ['First fact', 'Second fact']);
      await rig.coordinator.undo(receipt, action);
      expect((await rig.memory.loadState()).memoryEntries, isEmpty);
    },
  );

  test('a memory add leaves a receipt whose undo removes the entry', () async {
    final rig = await LearningRig.create();
    rig.model.review
      ..add(
        (_) => toolCall('memory', {
          'operations': [
            {'action': 'add', 'content': 'Prefers metric units.'},
            {'action': 'add', 'content': 'Works in Zagreb.'},
          ],
          'target': 'user',
        }),
      )
      ..add(
        (_) => toolCall('memory', {
          'action': 'add',
          'target': 'user',
          'content': 'Writes Dart.',
        }),
      )
      ..add((_) => text('Saved.'));
    await _review(rig, memory: true);

    final receipt = await _receipt(rig);
    final action = receipt.actions.single;
    expect(action.kind, LearningActionKind.userProfileAdded);
    expect(action.label, 'User profile updated');
    expect((await rig.memory.loadState()).userEntries, [
      'Prefers metric units.',
      'Works in Zagreb.',
      'Writes Dart.',
    ]);

    await rig.coordinator.undo(receipt, action);
    expect((await rig.memory.loadState()).userEntries, isEmpty);
    expect((await _receipt(rig)).actions, isEmpty);
  });

  test('memory undo refuses when memory changed since the review', () async {
    final rig = await LearningRig.create();
    rig.model.review
      ..add(
        (_) => toolCall('memory', {
          'action': 'add',
          'target': 'memory',
          'content': 'Build with flutter.',
        }),
      )
      ..add((_) => text('Saved.'));
    await _review(rig, memory: true);
    await rig.memory.addFromArchive(
      'A later fact.',
      target: HermesMemoryTarget.memory,
    );

    final receipt = await _receipt(rig);
    await expectLater(
      rig.coordinator.undo(receipt, receipt.actions.single),
      throwsA(
        isA<LearningActionException>().having(
          (error) => error.errorCode,
          'errorCode',
          AppErrorCode.agentLearningUndoConflict,
        ),
      ),
    );
    expect((await rig.memory.loadState()).memoryEntries, hasLength(2));
  });

  test(
    'an unattended replace is staged; approve applies it with an undo',
    () async {
      final rig = await LearningRig.create();
      await rig.memory.addFromArchive(
        'Uses imperial units.',
        target: HermesMemoryTarget.user,
      );
      rig.model.review
        ..add(
          (_) => toolCall('memory', {
            'action': 'replace',
            'target': 'user',
            'old_text': 'imperial',
            'content': 'Uses metric units.',
          }),
        )
        ..add((_) => text('Proposed.'));
      await _review(rig, memory: true);

      // Staged, not applied (D23).
      expect((await rig.memory.loadState()).userEntries, [
        'Uses imperial units.',
      ]);
      final receipt = await _receipt(rig);
      final proposal = receipt.actions.single;
      expect(proposal.kind, LearningActionKind.memoryProposalStaged);
      expect(proposal.label, contains('Memory → Pending'));
      final staged = MemoryProposal.fromJson(proposal.proposalJson!);
      expect(staged.target, 'user');
      expect(staged.operations.single['matched_entry'], 'Uses imperial units.');

      await rig.coordinator.approveProposal(receipt, proposal);
      expect((await rig.memory.loadState()).userEntries, [
        'Uses metric units.',
      ]);
      final after = await _receipt(rig);
      final applied = after.actions.single;
      expect(applied.kind, LearningActionKind.userProfileAdded);

      await rig.coordinator.undo(after, applied);
      expect((await rig.memory.loadState()).userEntries, [
        'Uses imperial units.',
      ]);
    },
  );

  test('discarding a staged proposal changes nothing', () async {
    final rig = await LearningRig.create();
    await rig.memory.addFromArchive(
      'Old fact.',
      target: HermesMemoryTarget.memory,
    );
    rig.model.review
      ..add(
        (_) => toolCall('memory', {
          'action': 'remove',
          'target': 'memory',
          'old_text': 'Old fact',
        }),
      )
      ..add((_) => text('Proposed.'));
    await _review(rig, memory: true);

    final receipt = await _receipt(rig);
    await rig.coordinator.undo(receipt, receipt.actions.single);
    expect((await rig.memory.loadState()).memoryEntries, ['Old fact.']);
    expect((await _receipt(rig)).actions, isEmpty);
  });

  test('/refine runs the combined prompt with the focus suffix', () async {
    final rig = await LearningRig.create();
    rig.settings = const AgentRuntimeSettings(backgroundLearningEnabled: false);
    rig.model.live.add((_) => text('Answer.'));
    await rig.liveTurn('Summarize the report.');
    rig.model.review.add((_) => text('Nothing to save.'));

    final receipt = await rig.coordinator.refine(
      conversationId: rig.conversationId,
      focus: '  prefer tables over prose  ',
    );
    expect(receipt.status, 'pending');
    await rig.coordinator.idle();

    final job = await rig.onlyJob();
    expect(job.kind, 'refine');
    expect(job.status, 'completed');
    expect(job.focus, 'prefer tables over prose');
    final message = rig.model.reviewRequests.single.lastUser;
    expect(
      message,
      startsWith('Review the conversation above and update two things:'),
    );
    expect(
      message,
      contains(
        'The user explicitly requested this review with the following focus '
        '— prioritize it over the general instructions above:\n'
        'prefer tables over prose\n\nYou can only call memory and skill '
        'management tools.',
      ),
    );
  });

  test('/refine applies an attended memory replacement', () async {
    final rig = await LearningRig.create();
    rig.settings = const AgentRuntimeSettings(backgroundLearningEnabled: false);
    await rig.memory.addFromArchive(
      'Uses imperial units.',
      target: HermesMemoryTarget.user,
    );
    rig.model.live.add((_) => text('Answer.'));
    await rig.liveTurn('Update my units.');
    rig.model.review
      ..add(
        (_) => toolCall('memory', {
          'action': 'replace',
          'target': 'user',
          'old_text': 'Uses imperial units.',
          'content': 'Uses metric units.',
        }),
      )
      ..add((_) => text('Updated.'));

    await rig.coordinator.refine(conversationId: rig.conversationId);
    await rig.coordinator.idle();

    expect((await rig.memory.loadState()).userEntries, ['Uses metric units.']);
    expect(rig.recordedFeatures, contains('tool_memory_asked'));
    expect(rig.recordedFeatures, isNot(contains('tool_memory_auto')));
    expect(
      (await _receipt(rig)).actions.single.kind,
      LearningActionKind.userProfileAdded,
    );
  });

  test(
    '/refine links a skill edit to its job with the refine reason',
    () async {
      final rig = await LearningRig.create();
      rig.settings = const AgentRuntimeSettings(
        backgroundLearningEnabled: false,
      );
      await rig.seedSkill('web-research');
      rig.model.live.add((_) => text('Answer.'));
      await rig.liveTurn('Improve citations.');
      rig.model.review
        ..add((_) => toolCall('skill_view', {'name': 'web-research'}))
        ..add(
          (_) => toolCall('skill_manage', {
            'operations': [
              {
                'action': 'patch',
                'name': 'web-research',
                'old_string': 'Cite sources at the end of the answer.',
                'new_string': 'Cite each source inline.',
              },
            ],
          }),
        )
        ..add((_) => text('Updated.'));

      await rig.coordinator.refine(conversationId: rig.conversationId);
      await rig.coordinator.idle();

      final version = (await rig.skills.versions('web-research')).first;
      expect(version.reason, 'refine');
      expect(version.learningJobId, (await rig.onlyJob()).id);
    },
  );

  test('/refine with nothing to review is skipped', () async {
    final rig = await LearningRig.create();
    final receipt = await rig.coordinator.refine(
      conversationId: rig.conversationId,
    );
    expect(receipt.status, 'skipped');
    expect(rig.model.requests, isEmpty);
  });
}
