// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';

import 'learning_rig.dart';

const _oldRule = 'Cite sources at the end of the answer.';
const _newRule = 'Cite each source inline, right after the claim it supports.';

void main() {
  test('acceptance: a correction patches the loaded skill in the background, '
      "and the next session's index and skill_view see the patch", () async {
    final rig = await LearningRig.create();
    await rig.seedSkill('web-research', body: _oldRule);

    // Turn 1: the agent loads the skill and answers the way it says.
    rig.model.live
      ..add((_) => toolCall('skill_view', {'name': 'web-research'}))
      ..add((_) => text('Three papers found. Sources: [1] [2] [3].'));
    await rig.liveTurn('Find recent papers on retrieval.');

    // Turn 2: the user corrects the style. The real skill nudge counter
    // fires on this turn (Hermes: 10 iterations since the last skill_manage).
    final chat = (await rig.sessions.getChatSession(rig.conversationId))!;
    await rig.sessions.patchSession(
      chat.id,
      const AgentSessionStatePatch(
        counters: SessionNudgeCounters(userTurnCount: 1, itersSinceSkill: 9),
      ),
    );
    rig.model.live.add((_) => text('Understood — inline from now on.'));
    final correction = await rig.liveTurn(
      'Stop putting the sources at the end, cite them inline next to each '
      'claim.',
    );
    expect(correction.outcome.reviewSkills, isTrue);

    // The review can only learn what it sees: it acts only when the
    // replayed conversation carries the user's correction.
    rig.model.review
      ..add(
        (request) =>
            request.messages.any(
              (message) => message.content.contains('cite them inline'),
            )
            ? toolCall('skill_view', {'name': 'web-research'})
            : text('Nothing to save.'),
      )
      ..add(
        (_) => toolCall('skill_manage', {
          'operations': [
            {
              'action': 'patch',
              'name': 'web-research',
              'old_string': _oldRule,
              'new_string': _newRule,
            },
            {
              'action': 'patch',
              'name': 'web-research',
              'old_string': 'description: "How to research the web."',
              'new_string':
                  'description: "Use when researching; cite sources inline."',
            },
          ],
        }),
      )
      ..add((_) => text('Updated web-research with the inline rule.'));

    await rig.coordinator.onTurnFinished(
      turn: correction.scope,
      outcome: correction.outcome,
      prompt: correction.prompt,
    );
    await rig.coordinator.idle();

    final receipt =
        (await rig.coordinator.watchReceipts(rig.conversationId).first).single;
    expect(receipt.status, 'completed');
    expect(receipt.turnRunId, correction.scope.run.id);
    final action = receipt.actions.single;
    expect(action.kind, LearningActionKind.skillPatched);
    expect(action.label, 'Updated skill: web-research');
    final history = await rig.skills.versions('web-research');
    expect(history.first.versionNumber, action.versionNumber);
    expect(history.first.actor, SkillActor.backgroundReview);
    expect(history.first.reason, 'background_review');

    // Next session, in another chat: the index and skill_view see it.
    final other = await rig.newConversation('Next week');
    final index = await rig.skills.index(
      availableTools: const {'skill_view', 'skills_list', 'skill_manage'},
    );
    final entry = index.values
        .expand((entries) => entries)
        .singleWhere((entry) => entry.name == 'web-research');
    expect(entry.description57, startsWith('Use when researching; cite'));
    rig.model.live
      ..add((_) => toolCall('skill_view', {'name': 'web-research'}))
      ..add((_) => text('Done.'));
    final next = await rig.liveTurn(
      'Find papers on RAG evaluation.',
      inConversation: other,
    );
    final rows = await rig.sessions.messagesForRun(
      next.scope.session.id,
      next.scope.run.id,
    );
    final viewed = rows.singleWhere((row) => row.role == SessionRole.tool);
    expect(viewed.text, contains(_newRule));
    expect(viewed.text, isNot(contains(_oldRule)));
  });
}
