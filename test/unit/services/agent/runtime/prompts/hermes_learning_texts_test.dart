// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/prompts/hermes_learning_texts.dart';

// Sentences copied from Hermes agent/background_review.py, agent/curator.py
// and agent/learn_prompt.py.
const _hermesMemoryReview =
    'Review the conversation above and consider saving to memory if '
    'appropriate.\n\n'
    'Memory has TWO distinct stores — pick the right one for each fact:\n'
    "  • USER.md (memory tool, target='user'): who the user is — persona, "
    'preferences, communication and work style, personal details they '
    'revealed, and expectations about how you should behave.\n'
    "  • MEMORY.md (memory tool, target='memory'): facts about the "
    'ENVIRONMENT you operate in — tool quirks, project conventions, config '
    'gotchas, paths and endpoints that matter.\n\n'
    'One fact goes to ONE store, never both — writing it to both bloats '
    'both files until they hit their size limits and crowds out the facts '
    "that matter; misrouting it puts it where the next session won't look. "
    'If the tool schema lists only one target, that store is the only one '
    'enabled — use it and skip the other.\n\n'
    'If something stands out, save it once, in the right store, using the '
    'memory tool with the matching target. If nothing is worth saving, just '
    "say 'Nothing to save.' and stop.";

const _hermesSkillReviewOpening =
    'Review the conversation above and update the skill library. Be ACTIVE '
    '— most sessions produce at least one skill update, even if small. A '
    'pass that does nothing is a missed learning opportunity, not a neutral '
    'outcome.';

const _hermesUnresolvedFailures =
    '  • Unresolved failures: if the session ended WITHOUT actually finding '
    'a working method — you tried several things, none worked, and told the '
    'user to check manually — do NOT write those attempts up as a '
    "'reliable workflow' or 'recommended approach'.";

const _hermesReadBeforeWrite =
    'Read-before-write (ENFORCED — skill_manage refuses otherwise): before '
    "you patch or edit an existing skill's SKILL.md, call skill_view(name) "
    'for that skill during this review.';

const _hermesCombinedPreference =
    '  1. UPDATE A CURRENTLY-LOADED SKILL. Check what skills were loaded via '
    '/skill-name or skill_view in the conversation.';

const _hermesCuratorGoal =
    'The goal of the skill collection is a LIBRARY OF CLASS-LEVEL '
    'INSTRUCTIONS AND EXPERIENTIAL KNOWLEDGE.';

const _hermesCuratorStructured =
    '## Structured summary (required)\n'
    '```yaml\n'
    'consolidations:\n'
    '  - from: <old-skill-name>\n'
    '    into: <umbrella-skill-name>\n'
    "    reason: <one short sentence — why merged, not just 'similar'>\n"
    'prunings:\n'
    '  - name: <skill-name>\n'
    '    reason: <one short sentence — why archived with no merge target>\n'
    '```';

const _hermesLearnOpening =
    '[/learn] The user wants you to learn a reusable skill from the request '
    'below, and save it.\n\nTHE REQUEST:\n';

void main() {
  test('memory review prompt is verbatim', () {
    expect(memoryReviewPrompt, _hermesMemoryReview);
  });

  test('skill and combined review prompts keep the Hermes body', () {
    expect(skillReviewPrompt, startsWith(_hermesSkillReviewOpening));
    for (final prompt in [skillReviewPrompt, combinedReviewPrompt]) {
      expect(prompt, contains(lessonLayerBlock));
      expect(prompt, contains(doNotCaptureBlock));
      expect(prompt, contains(_hermesUnresolvedFailures));
      expect(prompt, contains('/skill-name'));
      expect(prompt, contains("'Nothing to save.' and stop"));
    }
    expect(skillReviewPrompt, contains(_hermesReadBeforeWrite));
    expect(combinedReviewPrompt, contains(_hermesCombinedPreference));
    expect(combinedReviewPrompt, contains(memoryRoutingBlock));
  });

  test('Hermes CLI actions become in-app actions', () {
    for (final prompt in [skillReviewPrompt, combinedReviewPrompt]) {
      expect(prompt, isNot(contains('hermes curator')));
      expect(prompt, isNot(contains('hermes skills install')));
      expect(prompt, isNot(contains('external_dirs')));
      expect(prompt, contains('tap "Adopt" on it in the Skills library'));
      expect(prompt, contains("'unboundchat-agent'"));
      expect(prompt, contains('installed from the skill library or an import'));
    }
  });

  test('review scope and /refine focus follow Hermes', () {
    expect(
      reviewPromptFor(reviewMemory: true, reviewSkills: true),
      combinedReviewPrompt,
    );
    expect(
      reviewPromptFor(reviewMemory: true, reviewSkills: false),
      memoryReviewPrompt,
    );
    expect(
      reviewPromptFor(reviewMemory: false, reviewSkills: false),
      skillReviewPrompt,
    );
    expect(withRefineFocus('P', '  '), 'P');
    expect(
      withRefineFocus('P', ' tone '),
      'P\n\nThe user explicitly requested this review with the following '
      'focus — prioritize it over the general instructions above:\ntone',
    );
  });

  test('curator prompt keeps rules and output contract, drops ~/.hermes', () {
    expect(curatorReviewPrompt, contains(_hermesCuratorGoal));
    expect(curatorReviewPrompt, contains(_hermesCuratorStructured));
    expect(curatorReviewPrompt, contains('2. DO NOT delete any skill.'));
    expect(curatorReviewPrompt, contains('3c. DO NOT archive or prune'));
    expect(curatorReviewPrompt, isNot(contains('~/.hermes')));
    expect(curatorReviewPrompt, isNot(contains('hermes curator')));
    expect(curatorReviewPrompt, isNot(contains('#96962')));
    expect(curatorDryRunBanner, isNot(contains('hermes')));
    expect(
      buildCuratorPrompt('LIST', dryRun: true),
      '$curatorDryRunBanner\n\n$curatorReviewPrompt\n\nLIST',
    );
    expect(buildCuratorPrompt('LIST'), '$curatorReviewPrompt\n\nLIST');
  });

  test('learn prompt embeds the request and the adapted standards', () {
    final prompt = buildLearnPrompt(
      '  https://example.com/docs focus on auth ',
    );
    expect(
      prompt,
      startsWith(
        '${_hermesLearnOpening}https://example.com/docs focus on auth\n',
      ),
    );
    expect(prompt, contains(learnSourceHygiene));
    expect(prompt, contains(learnAuthoringStandards));
    expect(prompt, contains(learnKnowledgeSkillStandards));
    expect(
      buildLearnPrompt(null),
      contains(
        'THE REQUEST:\nthe workflow we just went through in this '
        'conversation — review the steps taken and distill them into a '
        'reusable skill\n',
      ),
    );
    expect(learnAuthoringStandards, contains('`UnboundChat`'));
    expect(learnAuthoringStandards, contains('metadata.hermes.requires_tools'));
    expect(learnAuthoringStandards, contains('`execute_code`'));
    // The only intended Hermes mentions are the agentskills.io metadata keys.
    final strayHermes = RegExp(
      r'hermes(?!\.tags|\.requires_tools)',
      caseSensitive: false,
    );
    expect(strayHermes.hasMatch(prompt), isFalse);
  });
}
