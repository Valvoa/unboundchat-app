// SPDX-License-Identifier: MIT
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart' show Message;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/hermes_tool_activity.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart'
    show chatClockProvider;
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_only_code_block.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_rich_message_content.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_tool_activity_bubble.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

/// A message body with four tools, in stock's verbose format.
const String verboseActivity =
    '📚 skill_view([\'name\'])\n'
    '{"name": "pdf"}\n'
    '💻 terminal\n'
    '```\n'
    'python3 /opt/hermes-agent/data/profiles/example/extract.py --input '
    '/tmp/relay_media_example2.pdf\n'
    '```\n'
    '📖 read_file([\'path\', \'limit\'])\n'
    '{"path": "/tmp/relay_media_example2.pdf", "limit": 180}\n'
    '📋 todo([\'merge\', \'todos\'])\n'
    '{"merge": true, "todos": [{"id": "files", "content": '
    '"Входящий PDF получен, текст извлечён:\\nсписок вымышленных рек.", '
    '"status": "in_progress"}]}';

Message _message(
  String content, {
  int id = 1,
  MessageRole role = MessageRole.assistant,
}) => Message(
  id: id,
  conversationId: 3,
  content: content,
  role: role,
  status: MessageStatus.sent,
  createdAt: DateTime(2026, 9, 18, 22, 48),
  webSearchUsed: false,
  localRevision: 1,
  pendingSync: false,
  isDeleted: false,
);

HermesConversationMessage _rich(
  String content, {
  int id = 1,
  MessageRole role = MessageRole.assistant,
  HermesTextFormat format = HermesTextFormat.markdown,
  HermesPrompt? prompt,
}) => HermesConversationMessage(
  message: _message(content, id: id, role: role),
  textFormat: format,
  reply: null,
  reactions: const [],
  relayBinding: null,
  prompt: prompt,
);

Widget _body(
  String content, {
  MessageRole role = MessageRole.assistant,
  HermesTextFormat format = HermesTextFormat.markdown,
  List<String> optionLabels = const [],
  double textScale = 1,
  Brightness brightness = Brightness.dark,
}) {
  final message = _rich(content, role: role, format: format);
  return createTestApp(
    overrides: const [],
    theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
    child: Scaffold(
      body: MediaQuery(
        data: MediaQueryData(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: true,
        ),
        child: SingleChildScrollView(
          child: HermesRichMessageContent(
            message: message,
            promptOwner: Object(),
            presentation: hermesBodyPresentation(
              message,
              nearbyPromptOptionLabels: optionLabels,
            ),
          ),
        ),
      ),
    ),
  );
}

List<Override> _goldenOverrides() => [
  // Match the day the PNGs were captured. Both this and createdAt are local
  // dates, so the label stays YESTERDAY in every host time zone.
  chatClockProvider.overrideWithValue(() => DateTime(2026, 9, 19, 12)),
];

void main() {
  setUp(initTestPreferences);

  testWidgets('the activity golden fixture keeps its September 19 day label', (
    tester,
  ) async {
    await pumpDesignGolden(
      tester,
      brightness: Brightness.dark,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: _goldenOverrides(),
      home: Scaffold(
        body: HermesMessageHistory(
          messages: [_message(verboseActivity)],
          controller: HermesMessageHistoryController(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('YESTERDAY'), findsOneWidget);
  });

  testWidgets('the verbose message renders four one-line tool rows', (
    tester,
  ) async {
    await tester.pumpWidget(_body(verboseActivity));
    await tester.pump();

    expect(find.byType(HermesToolActivityBubble), findsOneWidget);
    expect(find.byIcon(AppIcons.library), findsOneWidget);
    expect(find.byIcon(AppIcons.terminal), findsOneWidget);
    expect(find.byIcon(AppIcons.bookOpen), findsOneWidget);
    expect(find.byIcon(AppIcons.listTodo), findsOneWidget);
    // Collapsed: no code block is mounted until a row is tapped.
    expect(find.byType(TextOnlyCodeBlock), findsNothing);
    expect(find.textContaining('📚'), findsNothing);
    expect(find.textContaining('💻'), findsNothing);
    // The app's own names, never stock's identifiers or signatures.
    for (final title in ['Skill', 'Terminal', 'Read file', 'Task list']) {
      expect(find.textContaining(title, findRichText: true), findsOneWidget);
    }
    expect(find.textContaining('skill_view', findRichText: true), findsNothing);
  });

  testWidgets('a tool row expands and collapses independently', (tester) async {
    await tester.pumpWidget(_body(verboseActivity));
    await tester.pump();

    final terminalRow = find.byKey(
      const ValueKey('hermes-activity-row-activity-1-1'),
    );
    await tester.tap(terminalRow);
    await tester.pumpAndSettle();
    expect(find.byType(TextOnlyCodeBlock), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(TextOnlyCodeBlock),
        matching: find.textContaining('--input /tmp/relay_media_example2.pdf'),
      ),
      findsOneWidget,
    );

    // A second row opens without closing the first.
    await tester.tap(
      find.byKey(const ValueKey('hermes-activity-row-activity-1-0')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TextOnlyCodeBlock), findsNWidgets(2));

    await tester.tap(terminalRow);
    await tester.pumpAndSettle();
    expect(find.byType(TextOnlyCodeBlock), findsOneWidget);
  });

  testWidgets('an expanded args row shows real newlines, never an escape', (
    tester,
  ) async {
    await tester.pumpWidget(_body(verboseActivity));
    await tester.pump();

    await tester.tap(
      find.byKey(const ValueKey('hermes-activity-row-activity-1-3')),
    );
    await tester.pumpAndSettle();

    final rendered = tester
        .widgetList<Text>(find.byType(Text))
        .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
        .join('\n');
    expect(rendered, contains('Входящий PDF получен, текст извлечён:'));
    expect(rendered, contains('список вымышленных рек.'));
    // The literal two-character sequence backslash-n must be gone.
    expect(rendered.contains(r'\n'), isFalse);
    expect(rendered, contains('merge: true'));
  });

  testWidgets('more than four steps fold behind an "N steps" row', (
    tester,
  ) async {
    const six =
        '📚 skill_view([\'name\'])\n{"name": "a"}\n'
        '📚 skill_view([\'name\'])\n{"name": "b"}\n'
        '📚 skill_view([\'name\'])\n{"name": "c"}\n'
        '📚 skill_view([\'name\'])\n{"name": "d"}\n'
        '📚 skill_view([\'name\'])\n{"name": "e"}\n'
        '📚 skill_view([\'name\'])\n{"name": "f"}';
    await tester.pumpWidget(_body(six));
    await tester.pump();

    expect(find.text('6 steps'), findsOneWidget);
    expect(find.byIcon(AppIcons.library), findsNWidgets(3));

    await tester.tap(find.byKey(const ValueKey('hermes-activity-more')));
    await tester.pumpAndSettle();
    expect(find.byIcon(AppIcons.library), findsNWidgets(6));
    expect(find.text('Collapse'), findsOneWidget);
  });

  testWidgets('an expanded row survives a growth edit that appends steps', (
    tester,
  ) async {
    const before =
        '📚 skill_view([\'name\'])\n{"name": "pdf"}\n'
        '💻 terminal\n```\nls -la /tmp\n```';
    const after =
        '$before\n'
        '📖 read_file([\'path\'])\n{"path": "/tmp/a.pdf"}';

    await tester.pumpWidget(_body(before));
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey('hermes-activity-row-activity-1-1')),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('ls -la /tmp'), findsWidgets);

    await tester.pumpWidget(_body(after));
    await tester.pumpAndSettle();
    expect(find.byIcon(AppIcons.bookOpen), findsOneWidget);
    // Still open across the edit: the entry key did not move.
    expect(find.byType(TextOnlyCodeBlock), findsOneWidget);
    expect(find.textContaining('ls -la /tmp'), findsWidgets);
  });

  testWidgets('reduced motion settles expansion in a single zero pump', (
    tester,
  ) async {
    await tester.pumpWidget(_body(verboseActivity));
    await tester.pump();

    await tester.tap(
      find.byKey(const ValueKey('hermes-activity-row-activity-1-1')),
    );
    await tester.pump();
    // Complete after one zero-duration pump, and no size animator mounted.
    expect(find.byType(TextOnlyCodeBlock), findsOneWidget);
    expect(find.byType(AnimatedSize), findsNothing);
  });

  testWidgets('nothing overflows at text scale 2.0', (tester) async {
    tester.view.physicalSize = const Size(412, 892) * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(_body(verboseActivity, textScale: 2));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.byType(HermesToolActivityBubble), findsOneWidget);
  });

  testWidgets('each row is one ≥44px button node naming tool and summary', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(_body(verboseActivity));
    await tester.pump();

    final row = find.byKey(const ValueKey('hermes-activity-row-activity-1-0'));
    final semantics = tester.getSemantics(row);
    expect(semantics.label, 'Skill, pdf');
    final size = tester.getSize(row);
    expect(size.height, greaterThanOrEqualTo(44));
    handle.dispose();
  });

  testWidgets('semantic tap expands and collapses tool details', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    try {
      await tester.pumpWidget(_body(verboseActivity));
      final row = find.byKey(
        const ValueKey('hermes-activity-row-activity-1-1'),
      );
      var node = tester.getSemantics(row);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(node.flagsCollection.isExpanded, Tristate.isFalse);
      expect(node.childrenCount, 0);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pumpAndSettle();
      expect(find.byType(TextOnlyCodeBlock), findsOneWidget);
      node = tester.getSemantics(row);
      expect(node.flagsCollection.isExpanded, Tristate.isTrue);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pumpAndSettle();
      expect(find.byType(TextOnlyCodeBlock), findsNothing);
      expect(
        tester.getSemantics(row).flagsCollection.isExpanded,
        Tristate.isFalse,
      );
    } finally {
      handle.dispose();
    }
  });

  testWidgets('semantic tap reveals and folds hidden steps', (tester) async {
    final handle = tester.ensureSemantics();
    try {
      final six = List.generate(
        6,
        (i) => '📚 skill_view([\'name\'])\n{"name": "$i"}',
      ).join('\n');
      await tester.pumpWidget(_body(six));
      final more = find.byKey(const ValueKey('hermes-activity-more'));
      var node = tester.getSemantics(more);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(node.flagsCollection.isExpanded, Tristate.isFalse);
      expect(node.childrenCount, 0);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pumpAndSettle();
      expect(find.byIcon(AppIcons.library), findsNWidgets(6));
      node = tester.getSemantics(more);
      expect(node.flagsCollection.isExpanded, Tristate.isTrue);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pumpAndSettle();
      expect(find.byIcon(AppIcons.library), findsNWidgets(3));
      expect(
        tester.getSemantics(more).flagsCollection.isExpanded,
        Tristate.isFalse,
      );
    } finally {
      handle.dispose();
    }
  });

  testWidgets('a tool row without details has no semantic activation', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: HermesToolActivityBubble(
              messageId: 1,
              activity: HermesToolActivity(
                segments: const [
                  HermesToolStepsSegment(
                    firstIndex: 0,
                    entries: [
                      HermesToolActivityEntry(
                        glyph: '💻',
                        toolName: 'terminal',
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      final row = find.byKey(
        const ValueKey('hermes-activity-row-activity-1-0'),
      );
      final node = tester.getSemantics(row);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isFalse);
      expect(node.flagsCollection.isButton, isFalse);
      expect(node.flagsCollection.isExpanded, Tristate.none);
    } finally {
      handle.dispose();
    }
  });

  testWidgets('a ✅ choice renders as a muted status line, not a bubble', (
    tester,
  ) async {
    const chosen = '✅ Играть в видеоигры (Recommended)';
    await tester.pumpWidget(
      _body(chosen, optionLabels: const ['Играть в видеоигры (Recommended)']),
    );
    await tester.pump();

    expect(find.byType(HermesLifecycleAckLine), findsOneWidget);
    expect(find.byIcon(AppIcons.send), findsOneWidget);
    expect(find.text('Играть в видеоигры (Recommended)'), findsOneWidget);
    expect(find.textContaining('✅'), findsNothing);

    // Without the nearby option label it is an ordinary answer again.
    await tester.pumpWidget(_body(chosen));
    await tester.pump();
    expect(find.byType(HermesLifecycleAckLine), findsNothing);
  });

  testWidgets('an ordinary markdown answer is untouched', (tester) async {
    const answer =
        'PDF дошёл, содержимое читается ✅\n\nВнутри — список вымышленных рек.';
    await tester.pumpWidget(_body(answer));
    await tester.pump();

    expect(find.byType(HermesToolActivityBubble), findsNothing);
    expect(find.byType(HermesLifecycleAckLine), findsNothing);
    expect(find.textContaining('PDF дошёл'), findsWidgets);
  });

  testWidgets('a user message that looks like activity stays a user message', (
    tester,
  ) async {
    await tester.pumpWidget(_body(verboseActivity, role: MessageRole.user));
    await tester.pump();

    expect(find.byType(HermesToolActivityBubble), findsNothing);
  });

  testWidgets('the transcript drops the chrome for stock machinery', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    final entries = <HermesConversationMessage>[
      _rich(verboseActivity, id: 4),
      _rich('✅ Approved once', id: 5),
      _rich('PDF дошёл, содержимое читается.', id: 6),
    ];

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesMessageHistory(
            messages: entries.map((entry) => entry.message).toList(),
            richMessages: entries,
            controller: controller,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(HermesToolActivityBubble), findsOneWidget);
    expect(find.byType(HermesLifecycleAckLine), findsOneWidget);
    // Only the real answer keeps its Reply / Copy / Share row, and only the
    // answer and the activity bubble keep the `Hermes` header row.
    expect(find.byType(HermesMessageActions), findsOneWidget);
    // One header for the whole run: the activity bubble opens the block, and
    // the ack and the answer follow it inside the grouping window.
    expect(find.text('Hermes'), findsOneWidget);
  });

  group('accumulated progress bubble', () {
    // An accumulated progress bubble with invented payloads. It opens with a
    // headerless terminal fence, then two subagent steers, a file read and
    // another terminal call.
    const steerMessage =
        'Second check of the example sheet: Example Marina d.o.o. '
        'invoice EX-0000-1 for 100.00 is paid. Do not pay again!';
    const progressBubble =
        '```\n'
        '/opt/hermes-agent/data/example_records_1/run.py\n'
        'for p in B.glob("*.xls"):\n'
        '```\n'
        '🔀 delegate_task([\'action\', \'message\', \'subagent_id\'])\n'
        '{"action": "steer", "message": "$steerMessage", '
        '"subagent_id": "sa-0-0000000a"}\n'
        '🔀 delegate_task([\'action\', \'message\', \'subagent_id\'])\n'
        '{"action": "steer", "message": "Example sheet: Demo Boats d.o.o. '
        '200.00", '
        '"subagent_id": "sa-1-0000000b"}\n'
        '📖 read_file([\'limit\', \'path\'])\n'
        '{"limit": 70, "path": "/opt/hermes-agent/data/example_records_1/'
        'demo_registry/reference_examples.json"}\n'
        '💻 terminal\n'
        '```\n'
        'python3 -c \'import json,pathlib\'\n'
        '```';

    String renderedText(WidgetTester tester) => [
      for (final widget in tester.widgetList(find.byType(RichText)))
        (widget as RichText).text.toPlainText(),
    ].join('\n');

    testWidgets('every step is a quiet row; no signature or raw JSON shows', (
      tester,
    ) async {
      await tester.pumpWidget(_body(progressBubble));
      await tester.pump();

      expect(find.byType(HermesToolActivityBubble), findsOneWidget);
      // Five steps fold behind "5 steps"; unfold to see them all.
      await tester.tap(find.byKey(const ValueKey('hermes-activity-more')));
      await tester.pumpAndSettle();

      final text = renderedText(tester);
      expect(text, isNot(contains("(['")));
      expect(text, isNot(contains('{"action"')));
      expect(text, isNot(contains('delegate_task')));
      expect(text, contains('Subagent'));
      expect(text, contains('Steer · sa-0-0000000a'));
      expect(text, contains('Steer · sa-1-0000000b'));
      expect(text, contains('Read file'));
      expect(
        text,
        contains('…/demo_registry/reference_examples.json · 70 lines'),
      );
      expect(find.byIcon(AppIcons.gitBranch), findsNWidgets(2));
      expect(find.byIcon(AppIcons.terminal), findsNWidgets(2));
    });

    testWidgets('a steer row expands to its whole message', (tester) async {
      await tester.pumpWidget(_body(progressBubble));
      await tester.pump();

      await tester.tap(
        find.byKey(const ValueKey('hermes-activity-row-activity-1-1')),
      );
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byType(TextOnlyCodeBlock),
          matching: find.textContaining(steerMessage),
        ),
        findsOneWidget,
      );
    });

    testWidgets('an unknown tool gets a readable name and a short summary', (
      tester,
    ) async {
      final notes = 'n' * 200;
      await tester.pumpWidget(
        _body(
          '🦄 frobnicate_widget([\'target\', \'notes\'])\n'
          '{"target": "alpha", "notes": "$notes"}',
        ),
      );
      await tester.pump();

      expect(find.byIcon(AppIcons.buildOutlined), findsOneWidget);
      final text = renderedText(tester);
      expect(text, contains('Frobnicate widget'));
      expect(text, contains('target: alpha, notes: ${'n' * 48}…'));
      expect(text, isNot(contains(notes)));

      await tester.tap(
        find.byKey(const ValueKey('hermes-activity-row-activity-1-0')),
      );
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(TextOnlyCodeBlock),
          matching: find.textContaining(notes),
        ),
        findsOneWidget,
      );
    });

    testWidgets('text between steps renders as text, rows around it', (
      tester,
    ) async {
      await tester.pumpWidget(
        _body(
          '🔀 delegate_task([\'action\', \'subagent_id\'])\n'
          '{"action": "stop", "subagent_id": "sa-0-0000000a"}\n'
          'Both subagents agree: **do not pay** invoice EX-0000-1 again.\n'
          '📖 read_file([\'path\'])\n'
          '{"path": "/tmp/a.xml"}',
        ),
      );
      await tester.pump();

      expect(find.byType(HermesToolActivityBubble), findsOneWidget);
      final text = renderedText(tester);
      expect(text, contains('Both subagents agree: do not pay'));
      expect(text, contains('Stop · sa-0-0000000a'));
      expect(text, isNot(contains("(['")));
    });

    testWidgets(
      'the transcript: a bubble that opens with a bare fence after '
      'a terminal bubble is terminal rows, and mixed text keeps its actions',
      (tester) async {
        final entries = <HermesConversationMessage>[
          _rich('Check the example batch', id: 3, role: MessageRole.user),
          _rich('💻 terminal\n```\nls /opt/hermes-agent\n```', id: 4),
          _rich('Found the files; checking them now.', id: 5),
          _rich('```\npython3 check.py\n```', id: 6),
          _rich(
            '📖 read_file([\'path\'])\n{"path": "/tmp/a.xml"}\n'
            'The XML matches the registry.',
            id: 7,
          ),
        ];
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: HermesMessageHistory(
                messages: entries.map((entry) => entry.message).toList(),
                richMessages: entries,
                controller: HermesMessageHistoryController(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('hermes-tool-activity-6')), findsOne);
        expect(find.byKey(const ValueKey('hermes-tool-activity-7')), findsOne);
        // The answer (5) and the mixed bubble (7) keep Reply / Copy / Share;
        // the pure step bubbles (4, 6) do not. The user message has its own.
        expect(find.byType(HermesMessageActions), findsNWidgets(3));
      },
    );
  });

  group('hermesToolActivityIcon', () {
    test('every pinned stock glyph resolves away from the fallback', () {
      const mapped = <String>[
        '💻',
        '🖥️',
        '📖',
        '📚',
        '✍️',
        '📝',
        '🔎',
        '🔍',
        '📄',
        '🌐',
        '👆',
        '⌨️',
        '📸',
        '📜',
        '◀️',
        '👁️',
        '🖼️',
        '🎨',
        '🎬',
        '🔊',
        '🐍',
        '📋',
        '➕',
        '✔',
        '↩',
        '⏸',
        '▶',
        '💓',
        '📎',
        '🔗',
        '👀',
        '🧠',
        '💭',
        '🔀',
        '❓',
        '💬',
        '✉️',
        '💛',
        '💡',
        '⏰',
        '🔌',
        '🧪',
        '🏠',
        '🐦',
        '👥',
      ];
      for (final glyph in mapped) {
        expect(
          hermesToolActivityIcon(glyph, 'unknown_tool'),
          isNot(AppIcons.buildOutlined),
          reason: glyph,
        );
      }
    });

    test('the documented fallbacks and unknowns use the generic tool icon', () {
      // `🔧 patch` maps to the wrench on purpose; the rest are stock's own
      // fallbacks and the `"video"` literal-string registry bug.
      for (final glyph in [
        '🧭',
        '🔖',
        '🧱',
        '🪟',
        '🖱️',
        '⚙️',
        '⚡',
        'video',
        '🦄',
      ]) {
        expect(
          hermesToolActivityIcon(glyph, 'unknown_tool'),
          AppIcons.buildOutlined,
          reason: glyph,
        );
      }
    });

    test('the tool name is the fallback when the glyph is generic', () {
      expect(hermesToolActivityIcon('⚙️', 'terminal'), AppIcons.terminal);
      expect(hermesToolActivityIcon('⚡', 'kanban_add'), AppIcons.listChecks);
      expect(hermesToolActivityIcon('⚙️', 'Listing skills'), AppIcons.library);
    });
  });

  group('hermesActivitySummary', () {
    test('a fenced command summarises to its first line', () {
      const entry = HermesToolActivityEntry(
        glyph: '💻',
        toolName: 'terminal',
        fencedCommand: 'cd /tmp   \\\n  && ls -la',
      );
      expect(hermesActivitySummary(entry), 'cd /tmp \\');
    });

    test('an unknown tool summarises to unquoted key: value pairs', () {
      const entry = HermesToolActivityEntry(
        glyph: '⚡',
        toolName: 'fetch_record',
        argKeys: ['path', 'limit'],
        argsJson: '{"path": "/tmp/a.pdf", "limit": 180}',
      );
      expect(hermesActivitySummary(entry), 'path: /tmp/a.pdf, limit: 180');
    });

    test('a known tool leads with what it acted on', () {
      final l10n = lookupAppLocalizations(const Locale('en'));
      const read = HermesToolActivityEntry(
        glyph: '📖',
        toolName: 'read_file',
        argKeys: ['limit', 'path'],
        argsJson:
            '{"limit": 70, "path": "/opt/hermes-agent/data/'
            'example_records_1/demo_registry/reference_examples.json"}',
      );
      expect(
        hermesActivitySummary(read, l10n: l10n),
        '…/demo_registry/reference_examples.json · 70 lines',
      );
      expect(hermesToolTitle(read, l10n), 'Read file');

      const steer = HermesToolActivityEntry(
        glyph: '🔀',
        toolName: 'delegate_task',
        argKeys: ['action', 'message', 'subagent_id'],
        argsJson:
            '{"action": "steer", "message": "Example sheet", '
            '"subagent_id": "sa-1-0000000b"}',
      );
      expect(hermesActivitySummary(steer, l10n: l10n), 'Steer · sa-1-0000000b');
      expect(hermesToolTitle(steer, l10n), 'Subagent');
    });

    test('an identifier the app does not know is made readable', () {
      expect(humanizeHermesToolName('frobnicate_widget'), 'Frobnicate widget');
      expect(
        humanizeHermesToolName('mcp__github__create_issue'),
        'github · Create issue',
      );
      // Stock's non-verbose verb forms are already a phrase.
      expect(humanizeHermesToolName('Searching the web'), 'Searching the web');
    });

    test('nested values collapse and long summaries use a real ellipsis', () {
      const entry = HermesToolActivityEntry(
        glyph: '📋',
        toolName: 'todo',
        argKeys: ['merge', 'todos'],
        argsJson: '{"merge": true, "todos": [{"id": "a"}, {"id": "b"}]}',
      );
      expect(hermesActivitySummary(entry), 'merge: true, todos: [2]');

      final long = HermesToolActivityEntry(
        glyph: '📋',
        toolName: 'todo',
        argKeys: const ['note'],
        argsJson: '{"note": "${'x' * 400}"}',
      );
      expect(hermesActivitySummary(long).endsWith('…'), isTrue);
      expect(hermesActivitySummary(long).contains('...'), isFalse);
    });
  });

  group('goldens', () {
    setUpAll(loadDesignGoldenFonts);

    for (final brightness in Brightness.values) {
      for (final formFactor in DesignGoldenFormFactor.values) {
        testWidgets(
          '${brightness.name} ${formFactor.name} Hermes tool activity golden',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            final controller = HermesMessageHistoryController();
            final entries = <HermesConversationMessage>[
              _rich(verboseActivity, id: 4),
              _rich('✅ Approved once', id: 5),
            ];
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              overrides: _goldenOverrides(),
              formFactor: formFactor,
              home: Scaffold(
                body: HermesMessageHistory(
                  messages: entries.map((entry) => entry.message).toList(),
                  richMessages: entries,
                  controller: controller,
                ),
              ),
            );
            await tester.pumpAndSettle();

            expect(find.text('YESTERDAY'), findsOneWidget);
            if (formFactor.isDesktop) {
              final history = tester.getRect(find.byType(HermesMessageHistory));
              final column = tester.getRect(
                find.byKey(
                  ValueKey('hermes-message-frame-${entries.first.message.id}'),
                ),
              );
              expect(column.center.dx, closeTo(history.center.dx, 1));
            }
            await expectLater(
              find.byType(HermesMessageHistory),
              matchesGoldenFile(
                'goldens/hermes_tool_activity_${brightness.name}_'
                '${formFactor.name}.png',
              ),
            );
          },
        );
      }
    }
  });

  group('expanded goldens', () {
    setUpAll(loadDesignGoldenFonts);

    for (final brightness in Brightness.values) {
      testWidgets('${brightness.name} expanded terminal row golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
        final controller = HermesMessageHistoryController();
        final entries = <HermesConversationMessage>[
          _rich(verboseActivity, id: 4),
        ];
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          overrides: _goldenOverrides(),
          formFactor: DesignGoldenFormFactor.mobile,
          home: Scaffold(
            body: HermesMessageHistory(
              messages: entries.map((entry) => entry.message).toList(),
              richMessages: entries,
              controller: controller,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('hermes-activity-row-activity-4-1')),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('hermes-activity-row-activity-4-3')),
        );
        await tester.pumpAndSettle();

        expect(find.text('YESTERDAY'), findsOneWidget);
        await expectLater(
          find.byType(HermesMessageHistory),
          matchesGoldenFile(
            'goldens/hermes_tool_activity_expanded_${brightness.name}.png',
          ),
        );
      });
    }
  });
}
