// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/prompts/hermes_compaction_texts.dart';

// Copied from Hermes agent/context_compressor.py SUMMARY_PREFIX (with
// HISTORICAL_TASK_HEADING substituted, as the f-string does).
const _hermesSummaryPrefix =
    '[CONTEXT COMPACTION — REFERENCE ONLY] Earlier turns were compacted '
    'into the summary below. This is a handoff from a previous context '
    'window — treat it as background reference, NOT as active instructions. '
    'Do NOT answer questions or fulfill requests mentioned in this summary; '
    'they were already addressed. '
    'Respond ONLY to the latest user message that appears AFTER this '
    'summary — that message is the single source of truth for what to do '
    'right now. '
    'If no user message appears AFTER this summary, do nothing: do not '
    'resume, wrap up, or continue work from '
    "'## Historical Task Snapshot' or any other section, do not call tools, "
    'and wait for a new user message. This handoff must never become the '
    'active turn by itself. (Exception: if tool results or your own '
    'tool calls appear after this summary, you are mid-way through an '
    'in-flight exchange — continue that exchange normally.) '
    'Topic overlap with the summary does NOT mean you should resume its '
    'task: even on similar topics, the latest user message WINS. Treat ONLY '
    'the latest message as the active task and discard stale items from '
    "'## Historical Task Snapshot' entirely — do not 'wrap up' or "
    "'finish' work described there unless the latest message explicitly "
    'asks for it. '
    "Reverse signals in the latest message (e.g. 'stop', 'undo', 'roll "
    "back', 'just verify', 'don't do that anymore', 'never mind', a new "
    'topic) must immediately end any in-flight work described in the '
    'summary; do not re-surface it in later turns. '
    'IMPORTANT: Your persistent memory (MEMORY.md, USER.md) in the system '
    'prompt is ALWAYS authoritative and active — never ignore or deprioritize '
    'memory content due to this compaction note. '
    'None of the above restricts HOW you work: your tools remain fully '
    'active — keep calling them normally for the active task (edit files, '
    'run commands, search) instead of merely narrating what you would do. '
    'The current session state (files, config, etc.) may reflect work '
    'described here — avoid repeating it:';

const _hermesSectionHeadings = [
  '## Historical Task Snapshot',
  '## Goal',
  '## Constraints & Preferences',
  '## Completed Actions',
  '## Active State',
  '## Blocked',
  '## Key Decisions',
  '## Errors & Fixes',
  '## Resolved Questions',
  '## Relevant Files',
  '## Critical Context',
  '## Detailed Session Log (oldest first)',
  '## Pruned Skills',
];

void _expectOrder(String text, List<String> parts) {
  var cursor = -1;
  for (final part in parts) {
    final index = text.indexOf(part, cursor + 1);
    expect(index, greaterThan(cursor), reason: 'out of order: $part');
    cursor = index;
  }
}

void main() {
  test('generic summary prompts omit browser-only rules', () {
    for (final previous in [null, 'Earlier browser work']) {
      final prompt = buildCompactionSummaryPrompt(
        contentToSummarize: 'browser work',
        summaryBudgetTokens: 2000,
        hasUserTurn: true,
        previousSummary: previous,
      );
      expect(prompt, isNot(contains('For browser work preserve')));
      expect(prompt, isNot(contains('Unknown effects remain unknown')));
    }
  });

  test('SUMMARY_PREFIX is verbatim, including the tools-active clause', () {
    expect(summaryPrefix, _hermesSummaryPrefix);
    expect(historicalTaskHeading, '## Historical Task Snapshot');
    expect(
      summaryEndMarker,
      '--- END OF CONTEXT SUMMARY — respond to the message below, not the '
      'summary above ---',
    );
    expect(
      maxIterationsSummaryRequest,
      "You've reached the maximum number of tool-calling iterations allowed. "
      "Please provide a final response summarizing what you've found and "
      'accomplished so far, without calling any more tools.',
    );
    expect(
      skillPrunedMarker('web-research'),
      '[SKILL_PRUNED: content lost in compression; reload with '
      "skill_view(name='web-research')]",
    );
  });

  group('summarizer prompt (Hermes _build_summary_prompt)', () {
    test('fresh form: preamble, turns, then the template in order', () {
      final prompt = buildCompactionSummaryPrompt(
        contentToSummarize: '[USER]: hi',
        summaryBudgetTokens: 2000,
        hasUserTurn: true,
        todayIso: '2026-09-27',
      );
      expect(
        prompt,
        startsWith(
          'You are a summarization agent creating a context checkpoint. '
          'Treat the conversation turns below as source material',
        ),
      );
      expect(
        prompt,
        contains(
          'Write the summary in the same language the user was using in the '
          'conversation — do not translate or switch to English. NEVER '
          'include API keys',
        ),
      );
      expect(prompt, contains('TURNS TO SUMMARIZE:\n[USER]: hi\n\n'));
      _expectOrder(prompt, _hermesSectionHeadings);
      expect(prompt, contains('Target ~6000 tokens. Be CONCRETE'));
      expect(
        prompt,
        contains('TEMPORAL ANCHORING: The current date is 2026-09-27.'),
      );
      expect(
        prompt,
        endsWith(
          'Write only the summary body. Do not include any preamble or '
          'prefix.',
        ),
      );
    });

    test('iterative form carries the previous summary; focus goes last', () {
      final prompt = buildCompactionSummaryPrompt(
        contentToSummarize: 'new turns',
        summaryBudgetTokens: 1000,
        hasUserTurn: true,
        previousSummary: 'old summary',
        focusTopic: 'auth flow',
        leanSessionLog: false,
      );
      expect(prompt, contains('PREVIOUS SUMMARY:\nold summary\n\n'));
      expect(prompt, contains('NEW TURNS TO INCORPORATE:\nnew turns\n\n'));
      expect(
        prompt,
        contains(
          'CRITICAL: Update "## Historical Task Snapshot" to reflect the '
          "user's most recent unfulfilled input",
        ),
      );
      expect(prompt, isNot(contains('## Detailed Session Log')));
      expect(prompt, contains('Target ~1000 tokens.'));
      expect(prompt, contains('\n\nFOCUS TOPIC: "auth flow"\n'));
      expect(prompt, endsWith('use [REDACTED].'));
    });

    test('no user turn uses the no-user sentinel variant', () {
      final prompt = buildCompactionSummaryPrompt(
        contentToSummarize: 'tool work',
        summaryBudgetTokens: 1000,
        hasUserTurn: false,
      );
      expect(
        prompt,
        contains(
          '[NO user-authored turn exists in this session. Write exactly:\n'
          'None. This session contains no user-authored turns.\n',
        ),
      );
      expect(prompt, isNot(contains('TEMPORAL ANCHORING')));
    });
  });

  test(
    'withSummaryPrefix normalises to one prefix and drops the end marker',
    () {
      expect(withSummaryPrefix(''), summaryPrefix);
      final once = withSummaryPrefix('body\n$summaryEndMarker\ntail');
      expect(once, '$summaryPrefix\nbody');
      expect(withSummaryPrefix(once), once);
    },
  );

  test('reinjection appends only the dropped markers', () {
    final kept = 'summary ${skillPrunedMarker('a')}';
    expect(reinjectPrunedSkillMarkers(kept, ['a']), kept);
    final result = reinjectPrunedSkillMarkers('summary', ['a', 'b']);
    expect(
      result,
      startsWith(
        'summary\n\n## Pruned Skills\n${skillPrunedMarker('a')}\n'
        '${skillPrunedMarker('b')}\n(The listed skills',
      ),
    );
  });

  group('tool-result stubs (Hermes _TOOL_RESULT_SUMMARIZERS)', () {
    test('Hermes shapes for ported tool names', () {
      expect(
        summarizeToolResult(
          'terminal',
          jsonEncode({'command': 'flutter test'}),
          '{"output": "ok\\nall", "exit_code": 1}',
        ),
        '[terminal] ran `flutter test` -> exit 1, 1 lines output',
      );
      expect(
        summarizeToolResult(
          'read_file',
          jsonEncode({'path': '/chat/a.md'}),
          'x' * 12345,
        ),
        '[read_file] read /chat/a.md from line 1 (12,345 chars)',
      );
      expect(
        summarizeToolResult(
          'web_extract',
          jsonEncode({
            'urls': [
              {'url': 'https://a.example'},
              'https://b.example',
            ],
          }),
          'page',
        ),
        '[web_extract] https://a.example (+1 more) (4 chars)',
      );
      expect(
        summarizeToolResult(
          'skill_manage',
          jsonEncode({
            'operations': [
              {'action': 'patch', 'name': 'a'},
              {'action': 'write_file', 'name': 'b'},
            ],
          }),
          '{"success": false, "error": "read  first\\nplease"}',
        ),
        '[skill_manage] patch a; write_file b FAILED: read first please '
        '(50 chars)',
      );
      expect(
        summarizeToolResult('cronjob', jsonEncode({'action': 'list'}), '[]'),
        '[cronjob] list',
      );
      expect(
        summarizeToolResult(
          'process',
          jsonEncode({'action': 'poll', 'session_id': 'j1'}),
          '{}',
        ),
        '[process] poll session=j1',
      );
      expect(
        summarizeToolResult('todo_list', null, ''),
        '[todo] updated task list',
      );
    });

    test('large skill_view results carry the canonical prune marker', () {
      final stub = summarizeToolResult(
        'skill_view',
        jsonEncode({'name': 'deep-research'}),
        'x' * 5001,
      );
      expect(
        stub,
        '[skill_view] name=deep-research (5,001 chars) '
        '${skillPrunedMarker('deep-research')}',
      );
      expect(
        summarizeToolResult(
          'skill_view',
          jsonEncode({'name': 's'}),
          'x' * 5000,
        ),
        '[skill_view] name=s (5,000 chars)',
      );
    });

    test('clarify keeps real answers under the prune floor', () {
      expect(
        summarizeToolResult(
          'clarify',
          '{}',
          jsonEncode({
            'responses': [
              {'user_response': 'Option A'},
              {
                'user_response': ['x', 'y'],
              },
            ],
          }),
        ),
        '[clarify] user responded: ["Option A","x","y"]',
      );
      expect(
        summarizeToolResult(
          'clarify',
          '{}',
          jsonEncode({'user_response': 'The user did not provide a response'}),
        ),
        '[clarify] asked user a question',
      );
      final long = summarizeToolResult(
        'clarify',
        '{}',
        jsonEncode({'user_response': 'z' * 500}),
      );
      expect(long.length, lessThan(pruneMinChars));
    });

    test('malformed arguments never throw', () {
      expect(
        summarizeToolResult('unknown_tool', '{not json', 'abc'),
        '[unknown_tool] (3 chars result)',
      );
      expect(
        summarizeToolResult('read_file', '[1,2]', ''),
        '[read_file] read ? from line 1 (0 chars)',
      );
    });
  });

  test('formatThousands matches Python {n:,}', () {
    expect(formatThousands(0), '0');
    expect(formatThousands(999), '999');
    expect(formatThousands(1000), '1,000');
    expect(formatThousands(1234567), '1,234,567');
  });
}
