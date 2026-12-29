// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/hermes_tool_activity.dart';

/// Every fixture below is built from the pinned stock v2026.8.31 formats:
/// `gateway/run.py:4881-4933` (verbose entries), `:4991` (dedup suffix) and
/// `gateway/relay/adapter.py:3127-3255` (lifecycle acknowledgements).
void main() {
  group('parseHermesToolActivity', () {
    test('verbose entry with arguments keeps the JSON line separate', () {
      final activity = parseHermesToolActivity(
        '📚 skill_view([\'name\'])\n{"name": "pdf"}',
      );

      expect(activity, isNotNull);
      expect(activity!.entries, hasLength(1));
      final entry = activity.entries.single;
      expect(entry.glyph, '📚');
      expect(entry.toolName, 'skill_view');
      expect(entry.argKeys, ['name']);
      expect(entry.argsJson, '{"name": "pdf"}');
      expect(entry.fencedCommand, isNull);
    });

    test('terminal fence, then three headerless fences, is four entries', () {
      const first = '💻 terminal\n```\npython3 /opt/hermes-agent/run.py\n```';
      final single = parseHermesToolActivity(first);
      expect(single!.entries, hasLength(1));
      expect(
        single.entries.single.fencedCommand,
        'python3 /opt/hermes-agent/run.py',
      );

      // Consecutive terminal calls omit the repeated header
      // (gateway/run.py:4881) — so later fences have no header.
      const four =
          '$first\n'
          '```\npython3 /opt/hermes-agent/read.py\n```\n'
          '```\npdfinfo /tmp/relay_media_example1.pdf && pdftotext\n```\n'
          '```\nuv run --with pypdf --with pdfplumber python3 -\n```';
      final activity = parseHermesToolActivity(four);
      expect(activity, isNotNull);
      expect(activity!.entries, hasLength(4));
      expect(
        activity.entries.map((entry) => entry.toolName),
        everyElement('terminal'),
      );
      expect(activity.entries.map((entry) => entry.glyph), everyElement('💻'));
      expect(
        activity.entries.last.fencedCommand,
        'uv run --with pypdf --with pdfplumber python3 -',
      );
    });

    test('a multi-line fenced command survives whole', () {
      final activity = parseHermesToolActivity(
        '💻 terminal\n```\ncd /tmp \\\n  && ls -la\n```',
      );

      expect(activity!.entries.single.fencedCommand, 'cd /tmp \\\n  && ls -la');
    });

    test('an args payload with escaped newlines round-trips unmodified', () {
      // The parser stores stock's bytes; unescaping is a render concern and
      // is covered by the widget test.
      const raw = r'{"content": "line1\nline2"}';
      final activity = parseHermesToolActivity(
        '✍️ write_file([\'content\'])\n$raw',
      );

      expect(activity!.entries.single.argsJson, raw);
      expect(jsonDecode(raw), {'content': 'line1\nline2'});
    });

    test('a verbose message with four tools is exactly four entries', () {
      const content =
          '📚 skill_view([\'name\'])\n'
          '{"name": "pdf"}\n'
          '💻 terminal\n'
          '```\n'
          'python3 /opt/hermes-agent/data/profiles/example/extract.py\n'
          '```\n'
          '📖 read_file([\'path\', \'limit\'])\n'
          '{"path": "/tmp/relay_media_example2.pdf", "limit": 180}\n'
          '📋 todo([\'merge\', \'todos\'])\n'
          '{"merge": true, "todos": [{"id": "files", "content": '
          '"Входящий PDF example2.pdf получен, текст извлечён: список '
          'вымышленных рек.", "status": "in_progress"}]}';

      final activity = parseHermesToolActivity(content);
      expect(activity, isNotNull);
      expect(activity!.entries.map((entry) => entry.toolName), [
        'skill_view',
        'terminal',
        'read_file',
        'todo',
      ]);
      expect(activity.entries[1].fencedCommand, isNotNull);
      expect(activity.entries[3].argKeys, ['merge', 'todos']);
      expect(activity.entries[3].argsJson, contains('Входящий PDF'));
    });

    test('a growth edit leaves already-rendered entries identical', () {
      const before =
          '📚 skill_view([\'name\'])\n'
          '{"name": "pdf"}\n'
          '💻 terminal\n```\nls -la\n```';
      const after =
          '$before\n'
          '📖 read_file([\'path\'])\n'
          '{"path": "/tmp/a.pdf"}\n'
          '📋 todo([\'merge\'])\n'
          '{"merge": true}';

      final first = parseHermesToolActivity(before)!;
      final grown = parseHermesToolActivity(after)!;
      expect(grown.entries, hasLength(4));
      for (var index = 0; index < first.entries.length; index++) {
        final a = first.entries[index];
        final b = grown.entries[index];
        expect(b.keyAt(index), a.keyAt(index));
        expect(b.toolName, a.toolName);
        expect(b.argsJson, a.argsJson);
        expect(b.fencedCommand, a.fencedCommand);
      }
    });

    test('the dedup suffix becomes a repeat count, not part of the name', () {
      final activity = parseHermesToolActivity(
        '🔍 web_search([\'query\']) (×3)',
      );

      expect(activity!.entries.single.toolName, 'web_search');
      expect(activity.entries.single.argKeys, ['query']);
      expect(activity.entries.single.repeatCount, 3);
    });

    test('a dedup suffix on the args line is still a repeat count', () {
      final activity = parseHermesToolActivity(
        '📖 read_file([\'path\'])\n{"path": "/tmp/a"} (×2)',
      );

      expect(activity!.entries.single.argsJson, '{"path": "/tmp/a"}');
      expect(activity.entries.single.repeatCount, 2);
    });

    test('non-verbose verb forms are recognised', () {
      expect(
        parseHermesToolActivity('📚 Listing skills')!.entries.single.toolName,
        'Listing skills',
      );
      final search = parseHermesToolActivity('🔍 Searching the web for cats')!;
      expect(search.entries.single.toolName, 'Searching the web');
      expect(search.entries.single.preview, 'cats');
    });

    test('an ordinary answer that starts with an emoji is NEVER activity', () {
      // This is the guard that protects every real answer in the app.
      const answers = <String>[
        '✅ Играть в видеоигры (Recommended)',
        '🔍 Here is what I found: the river list is in the PDF.',
        'PDF дошёл, содержимое читается ✅\n\n'
            'Внутри — список вымышленных рек:\n'
            '- блоки «Северные–южные» и «Восточные–западные».',
        '## 📋 Plan\n\n1. Read the file\n2. Summarise it',
        '📖 Reading is fun, and so is writing.',
        'Here is the script:\n```python\nprint(1)\n```',
        '💻 Let me run that for you.',
        '🎉',
        '',
        '   ',
      ];

      for (final answer in answers) {
        expect(
          parseHermesToolActivity(answer),
          isNull,
          reason: 'must render as a normal answer: $answer',
        );
      }
    });

    test('a fenced block with a language tag is not activity', () {
      expect(
        parseHermesToolActivity('💻 terminal\n```bash\nls -la\n```'),
        isNull,
      );
    });

    test('a leading headerless fence with no prior entry is not activity', () {
      expect(parseHermesToolActivity('```\nls -la\n```'), isNull);
    });

    test('text after a step is kept verbatim, never swallowed', () {
      // This used to reject the whole message, which left the step's raw
      // signature and JSON on screen. Now the step is a row and the words
      // are exactly the words.
      final activity = parseHermesToolActivity(
        '📚 skill_view([\'name\'])\n'
        '{"name": "pdf"}\n'
        'Here is what I learned from the skill.\n'
        'It explains how to read a PDF.',
      )!;

      expect(activity.hasProse, isTrue);
      expect(activity.entries.single.toolName, 'skill_view');
      expect(activity.segments, hasLength(2));
      expect(
        (activity.segments[1] as HermesToolProseSegment).text,
        'Here is what I learned from the skill.\n'
        'It explains how to read a PDF.',
      );
      expect(
        activity.proseText,
        'Here is what I learned from the skill.\n'
        'It explains how to read a PDF.',
      );
    });

    test('a bare glyph + snake_case word with no argspec is not activity', () {
      // `⚙️ tip` style prose would otherwise be indistinguishable.
      expect(parseHermesToolActivity('⚙️ tip'), isNull);
    });
  });

  group('accumulated progress bubble', () {
    // An accumulated progress bubble in stock's verbose format
    // (`gateway/run.py:4913-4933`). It OPENS with a headerless terminal
    // fence: the previous step was a terminal call, and stock only
    // writes the `💻 terminal` header once per run of them.
    const delegateSteer0 =
        '🔀 delegate_task([\'action\', \'message\', \'subagent_id\'])\n'
        '{"action": "steer", "message": "Second check of the example sheet: '
        'Example Marina d.o.o. invoice EX-0000-1 for 100.00 is paid, '
        'order EX-ORDER-0001. Do not pay again!", '
        '"subagent_id": "sa-0-0000000a"}';
    const delegateSteer1 =
        '🔀 delegate_task([\'action\', \'message\', \'subagent_id\'])\n'
        '{"action": "steer", "message": "Example sheet: Demo Boats d.o.o. '
        '200.00 is paid, order EX-ORDER-0002 row 2 offer EX-OFFER-01.", '
        '"subagent_id": "sa-1-0000000b"}';
    const readFile =
        '📖 read_file([\'limit\', \'path\'])\n'
        '{"limit": 70, "path": "/opt/hermes-agent/data/example_records_1/'
        'demo_registry/reference_examples.json"}';
    const terminal =
        '💻 terminal\n'
        '```\n'
        'python3 -c \'import json,pathlib;B=pathlib.Path("/opt/x")\n'
        'for g in d["groups"]:\n'
        ' if g["group_id"] not in ("X0001",):\n'
        '  print("\\n##",g["group_id"])\'\n'
        '```';
    const headerlessFence =
        '```\n'
        '/opt/hermes-agent/data/example_records_1/run.py\n'
        'for p in B.glob("*.xls"):\n'
        ' s=xlrd.open_workbook(p).sheet_by_index(0)\n'
        '```';
    const progressBubble =
        '$headerlessFence\n$delegateSteer0\n$delegateSteer1\n$readFile\n'
        '$terminal';

    test('the accumulated bubble is five steps, no text', () {
      final activity = parseHermesToolActivity(progressBubble);

      expect(activity, isNotNull);
      expect(activity!.hasProse, isFalse);
      expect(activity.entries.map((entry) => entry.toolName), [
        'terminal',
        'delegate_task',
        'delegate_task',
        'read_file',
        'terminal',
      ]);
      expect(activity.entries.first.glyph, '💻');
      expect(
        activity.entries.first.fencedCommand,
        startsWith('/opt/hermes-agent/data/example_records_1/run.py'),
      );
      expect(activity.entries[1].argKeys, ['action', 'message', 'subagent_id']);
      expect(activity.entries[2].argsJson, contains('sa-1-0000000b'));
      expect(activity.entries[3].argsJson, contains('"limit": 70'));
      expect(activity.endsInTerminalFence, isTrue);
    });

    test('a bubble of headerless fences needs the turn to vouch for it', () {
      const bare = '$headerlessFence\n```\nls -la\n```';
      // Alone it is indistinguishable from a code-block answer.
      expect(parseHermesToolActivity(bare), isNull);

      final continued = parseHermesToolActivity(bare, continuesTerminal: true)!;
      expect(continued.entries, hasLength(2));
      expect(continued.entries.map((entry) => entry.toolName), [
        'terminal',
        'terminal',
      ]);
    });

    test('a thinking line between steps stays text between the rows', () {
      final activity = parseHermesToolActivity(
        '$delegateSteer0\n'
        '💬 Checking the example registry before doing anything.\n'
        '$readFile',
      )!;

      expect(activity.segments, hasLength(3));
      final steps = activity.segments.whereType<HermesToolStepsSegment>();
      expect(steps.map((segment) => segment.firstIndex), [0, 1]);
      expect(
        (activity.segments[1] as HermesToolProseSegment).text,
        '💬 Checking the example registry before doing anything.',
      );
      // Keys stay message-wide.
      expect(activity.entries[1].keyAt(1), '1:📖:read_file');
    });

    test('an unknown and an MCP tool are steps too', () {
      final activity = parseHermesToolActivity(
        '⚡ frobnicate_widget([\'target\'])\n{"target": "alpha"}\n'
        '⚙️ mcp__GitHub__createIssue([\'title\'])\n{"title": "Fix it"}',
      )!;

      expect(activity.entries.map((entry) => entry.toolName), [
        'frobnicate_widget',
        'mcp__GitHub__createIssue',
      ]);
      expect(activity.hasProse, isFalse);
    });

    test('in a mixed message only unambiguous shapes become rows', () {
      final activity = parseHermesToolActivity(
        '$readFile\n'
        'Here is the plan.\n'
        '🤔 hmm...\n'
        '```python\n'
        '📖 read_file([\'path\'])\n'
        '```',
      )!;

      // `🤔 hmm...` is a stock shape (`tool...`) but also plain words, and a
      // step-looking line inside the model's own code block is code.
      expect(activity.entries.single.toolName, 'read_file');
      expect(
        activity.proseText,
        'Here is the plan.\n'
        '🤔 hmm...\n'
        '```python\n'
        '📖 read_file([\'path\'])\n'
        '```',
      );
    });

    test('an ASCII symbol never opens a step', () {
      expect(parseHermesToolActivity('+ install\n```\nnpm i\n```'), isNull);
      expect(parseHermesToolActivity('| a | b |\n|---|---|'), isNull);
    });
  });

  group('parseHermesLifecycleAck', () {
    test('every fixed stock literal maps to its kind', () {
      const expected = <String, HermesLifecycleAckKind>{
        '✅ Approved once': HermesLifecycleAckKind.approved,
        '✅ Approved for session': HermesLifecycleAckKind.approved,
        '✅ Approved permanently': HermesLifecycleAckKind.approved,
        '🔒 Always approve': HermesLifecycleAckKind.approved,
        'Resolved': HermesLifecycleAckKind.approved,
        '❌ Denied': HermesLifecycleAckKind.denied,
        '❌ Cancelled': HermesLifecycleAckKind.denied,
        '⌛ Approval expired — no command was waiting.':
            HermesLifecycleAckKind.expired,
        '⌛ That prompt is no longer waiting for an answer. Send your reply '
                'as a normal message.':
            HermesLifecycleAckKind.expired,
        '✏️ Type your answer:': HermesLifecycleAckKind.typeYourAnswer,
      };

      expected.forEach((literal, kind) {
        final ack = parseHermesLifecycleAck(literal);
        expect(ack, isNotNull, reason: literal);
        expect(ack!.kind, kind, reason: literal);
        expect(ack.text, literal);
      });
    });

    test('heartbeat, warning and blocked prefixes are recognised', () {
      expect(
        parseHermesLifecycleAck(
          '⏳ Working — 6 min — iteration 12/50, '
          'terminal',
        )!.kind,
        HermesLifecycleAckKind.working,
      );
      expect(
        parseHermesLifecycleAck(
          '⚠️ No activity for 5 min. If the agent does not respond soon, it '
          'will be timed out in 10 min. You can continue waiting or use '
          '/reset.',
        )!.kind,
        HermesLifecycleAckKind.warning,
      );
      expect(
        parseHermesLifecycleAck(
          '⛔ /reset is admin-only here. Ask an admin.',
        )!.kind,
        HermesLifecycleAckKind.blocked,
      );
    });

    test('a ✅ choice is an ack ONLY against a nearby option label', () {
      const chosen = '✅ Играть в видеоигры (Recommended)';

      expect(
        parseHermesLifecycleAck(
          chosen,
          nearbyPromptOptionLabels: const [
            'Играть в видеоигры (Recommended)',
            'Путешествовать',
          ],
        )!.kind,
        HermesLifecycleAckKind.choice,
      );
      expect(parseHermesLifecycleAck(chosen), isNull);
      expect(
        parseHermesLifecycleAck(
          chosen,
          nearbyPromptOptionLabels: const ['Путешествовать'],
        ),
        isNull,
      );
    });

    test('displayText drops the glyph but keeps stock wording', () {
      expect(parseHermesLifecycleAck('❌ Denied')!.displayText, 'Denied');
      expect(parseHermesLifecycleAck('Resolved')!.displayText, 'Resolved');
      expect(
        parseHermesLifecycleAck('⏳ Working — 6 min')!.displayText,
        'Working — 6 min',
      );
    });

    test('a multi-line message is never an ack', () {
      expect(parseHermesLifecycleAck('❌ Denied\nand here is why'), isNull);
    });
  });

  group('hermesTurnSignal', () {
    test('the three stock reactions map to their signal', () {
      expect(hermesTurnSignalFor('\u{1F440}'), HermesTurnSignal.pickedUp);
      expect(hermesTurnSignalFor('\u{2705}'), HermesTurnSignal.completed);
      expect(hermesTurnSignalFor('\u{274C}'), HermesTurnSignal.failed);
    });

    test('a missing or extra variation selector is the same signal', () {
      // Stock sends these bare, but a relay, a client or a database
      // round-trip may add or drop U+FE0F / U+FE0E.
      expect(
        hermesTurnSignalFor('\u{2705}\u{FE0F}'),
        HermesTurnSignal.completed,
      );
      expect(hermesTurnSignalFor('\u{274C}\u{FE0F}'), HermesTurnSignal.failed);
      expect(
        hermesTurnSignalFor('\u{1F440}\u{FE0F}'),
        HermesTurnSignal.pickedUp,
      );
      expect(
        hermesTurnSignalFor('\u{1F440}\u{FE0E}'),
        HermesTurnSignal.pickedUp,
      );
      expect(
        hermesTurnSignalFor(' \u{2705}\u{FE0F} '),
        HermesTurnSignal.completed,
      );
    });

    test('anything outside the vocabulary carries no signal', () {
      for (final emoji in ['\u{2713}', '\u{2665}', '', '\u{1F44D}', 'ok']) {
        expect(hermesTurnSignalFor(emoji), isNull, reason: emoji);
      }
    });

    test('a snapshot resolves failed > completed > pickedUp', () {
      expect(hermesTurnSignal(const []), isNull);
      expect(hermesTurnSignal(const ['\u{2665}']), isNull);
      expect(hermesTurnSignal(const ['\u{1F440}']), HermesTurnSignal.pickedUp);
      expect(
        hermesTurnSignal(const ['\u{1F440}', '\u{2705}']),
        HermesTurnSignal.completed,
      );
      expect(
        hermesTurnSignal(const ['\u{2705}', '\u{1F440}']),
        HermesTurnSignal.completed,
      );
      expect(
        hermesTurnSignal(const ['\u{2705}', '\u{274C}', '\u{1F440}']),
        HermesTurnSignal.failed,
      );
      expect(
        hermesTurnSignal(const ['\u{274C}', '\u{2705}']),
        HermesTurnSignal.failed,
      );
    });

    test('non-lifecycle reactions pass through, foldable ones do not', () {
      const snapshot = ['\u{1F440}', '\u{2665}', '\u{2705}', '\u{2713}'];
      expect(
        hermesNonLifecycleReactions(
          snapshot,
          emojiOf: (emoji) => emoji,
          foldable: (_) => true,
        ),
        ['\u{2665}', '\u{2713}'],
      );
    });

    test('a reaction that is not foldable keeps its chip whatever it says', () {
      // A user-set reaction is structurally impossible today, but if one ever
      // arrives it must not be re-read as the relay's delivery bookkeeping.
      const snapshot = ['\u{1F440}', '\u{2705}'];
      expect(
        hermesNonLifecycleReactions(
          snapshot,
          emojiOf: (emoji) => emoji,
          foldable: (_) => false,
        ),
        snapshot,
      );
    });
  });
}
