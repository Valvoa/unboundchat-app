// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/services/agent/runtime/contracts/learning.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/learning/learning_commands.dart';
import 'package:unboundchat/services/agent/runtime/learning/review_policy.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';

import 'package:unboundchat/services/agent/trace/agent_trace.dart';

import 'learning_rig.dart';

RuntimeTurnScope _scope(
  RuntimeTurnScope base, {
  AgentRunTrace? trace,
  TurnKind? kind,
  bool? privateChat,
}) => RuntimeTurnScope(
  run: base.run,
  trace: trace ?? base.trace,
  session: base.session,
  kind: kind ?? base.kind,
  model: base.model,
  workspace: base.workspace,
  token: base.token,
  surface: base.surface,
  skillLedger: base.skillLedger,
  skillViews: base.skillViews,
  memoryApplier: base.memoryApplier,
  trustedUrlFetchHosts: base.trustedUrlFetchHosts,
  attended: base.attended,
  skillActor: base.skillActor,
  userRequestedSkillEdit: base.userRequestedSkillEdit,
  privateChat: privateChat ?? base.privateChat,
  projectId: base.projectId,
  settings: base.settings,
);

TurnOutcome _outcome({
  TurnStopReason reason = TurnStopReason.completed,
  String? finalText = 'Answer.',
  bool memory = false,
  bool skills = true,
}) => TurnOutcome(
  reason: reason,
  finalText: finalText,
  iterationsUsed: 1,
  toolCallCount: 0,
  reviewMemory: memory,
  reviewSkills: skills,
);

void main() {
  test('eligibility matrix: only a finished live, non-private turn with a '
      'trigger and learning on spawns a review job', () async {
    final rig = await LearningRig.create();
    rig.model.live.add((_) => text('Answer.'));
    final parent = await rig.liveTurn('Hello');
    final live = parent.scope;
    final cases =
        <String, (RuntimeTurnScope, TurnOutcome, AgentRuntimeSettings)>{
          'child': (
            _scope(live, kind: TurnKind.child),
            _outcome(),
            const AgentRuntimeSettings(),
          ),
          'review': (
            _scope(live, kind: TurnKind.review),
            _outcome(),
            const AgentRuntimeSettings(),
          ),
          'scheduled': (
            _scope(live, kind: TurnKind.scheduled),
            _outcome(),
            const AgentRuntimeSettings(),
          ),
          'curator': (
            _scope(live, kind: TurnKind.curator),
            _outcome(),
            const AgentRuntimeSettings(),
          ),
          'private': (
            _scope(live, privateChat: true),
            _outcome(),
            const AgentRuntimeSettings(),
          ),
          'switch off': (
            live,
            _outcome(),
            const AgentRuntimeSettings(backgroundLearningEnabled: false),
          ),
          'empty answer': (
            live,
            _outcome(finalText: '  '),
            const AgentRuntimeSettings(),
          ),
          'no answer': (
            live,
            _outcome(finalText: null),
            const AgentRuntimeSettings(),
          ),
          'cancelled': (
            live,
            _outcome(reason: TurnStopReason.cancelled),
            const AgentRuntimeSettings(),
          ),
          'model failed': (
            live,
            _outcome(reason: TurnStopReason.modelFailed),
            const AgentRuntimeSettings(),
          ),
          'no trigger': (
            live,
            _outcome(skills: false),
            const AgentRuntimeSettings(),
          ),
        };
    for (final entry in cases.entries) {
      final (scope, outcome, settings) = entry.value;
      rig.settings = settings;
      await rig.coordinator.onTurnFinished(
        turn: scope,
        outcome: outcome,
        prompt: parent.prompt,
      );
      expect(await rig.allJobs(), isEmpty, reason: entry.key);
    }

    rig.settings = const AgentRuntimeSettings();
    await rig.coordinator.onTurnFinished(
      turn: live,
      outcome: _outcome(
        reason: TurnStopReason.iterationCapSummary,
        memory: true,
      ),
      prompt: parent.prompt,
    );
    await rig.coordinator.idle();
    final job = await rig.onlyJob();
    expect(job.kind, 'combinedReview');
    expect(job.reviewMemory, isTrue);
    expect(job.reviewSkills, isTrue);
  });

  test(
    'a second trigger while a review runs is dropped (one per chat)',
    () async {
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Answer.'));
      final parent = await rig.liveTurn('Hello');
      await rig.jobs.insertPending(
        kind: 'skillReview',
        conversationId: rig.conversationId,
      );
      await rig.coordinator.onTurnFinished(
        turn: parent.scope,
        outcome: _outcome(),
        prompt: parent.prompt,
      );
      expect(await rig.allJobs(), hasLength(1));
    },
  );

  test('job kind follows Hermes _PROMPT_NAME_BY_SCOPE', () {
    expect(
      reviewJobKind(reviewMemory: true, reviewSkills: true),
      LearningJobKind.combinedReview,
    );
    expect(
      reviewJobKind(reviewMemory: true, reviewSkills: false),
      LearningJobKind.memoryReview,
    );
    expect(
      reviewJobKind(reviewMemory: false, reviewSkills: true),
      LearningJobKind.skillReview,
    );
  });

  test(
    'memory joins the whitelist only for a memory review with a store on',
    () {
      const on = AgentRuntimeSettings();
      const off = AgentRuntimeSettings(
        memoryEnabled: false,
        userProfileEnabled: false,
      );
      const base = {
        'skills_list',
        'skill_view',
        'skill_manage',
        'read_file',
        'search_files',
      };
      expect(reviewDispatchWhitelist(reviewMemory: false, settings: on), base);
      expect(reviewDispatchWhitelist(reviewMemory: true, settings: on), {
        ...base,
        'memory',
      });
      expect(reviewDispatchWhitelist(reviewMemory: true, settings: off), base);
    },
  );

  test('review prompts are the Hermes texts plus the restriction sentence', () {
    const texts = HermesPromptTextsAdapter();
    final memoryOnly = reviewUserMessage(
      texts: texts,
      reviewMemory: true,
      reviewSkills: false,
      whitelist: const {'memory'},
    );
    expect(memoryOnly, startsWith(texts.memoryReviewPrompt));
    expect(
      memoryOnly.substring(texts.memoryReviewPrompt.length),
      '\n\nYou can only call memory and skill management tools. Other tools '
      'will be denied at runtime — do not attempt them.',
    );
    final skills = reviewUserMessage(
      texts: texts,
      reviewMemory: false,
      reviewSkills: true,
      whitelist: const {},
      focus: '   ',
    );
    expect(skills, startsWith(texts.skillReviewPrompt));
    expect(skills, contains('\n\nYou can only call skill management tools.'));
  });

  test('input budget: 0.75 × context, max 600k, 120k when unknown', () {
    expect(reviewInputTokenBudget(null), 120000);
    expect(reviewInputTokenBudget(0), 120000);
    expect(reviewInputTokenBudget(200000), 150000);
    expect(reviewInputTokenBudget(1000000), 600000);
    expect(reviewMaxIterations, TurnPolicy.review.maxIterations);
  });

  test(
    '/learn sends the Hermes learn prompt and allows user-skill edits',
    () async {
      const texts = HermesPromptTextsAdapter();
      expect(
        learnTurnText(texts, 'https://example.com/docs focus on auth'),
        texts.learnPrompt('https://example.com/docs focus on auth'),
      );
      expect(
        learnTurnText(texts, 'x'),
        startsWith('[/learn] The user wants you to learn a reusable skill'),
      );
      final rig = await LearningRig.create();
      rig.model.live.add((_) => text('Answer.'));
      final parent = await rig.liveTurn('Hello');
      final original = _scope(parent.scope, trace: _LearnTrace());
      final scope = withUserRequestedSkillEdit(original);
      expect(scope.trace, same(original.trace));
      expect(parent.scope.userRequestedSkillEdit, isFalse);
      expect(scope.userRequestedSkillEdit, isTrue);
      expect(scope.run.id, parent.scope.run.id);
      expect(scope.surface, same(parent.scope.surface));
    },
  );
}

class _LearnTrace extends NoopAgentRunTrace {}
