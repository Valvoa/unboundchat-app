// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/code_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/runtime_v2_streaming_answer.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_aware_markdown.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_skeleton.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_steps.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/silent_error_log_capture.dart';
import 'ui_blocks_fixtures.dart';

void main() {
  for (final status in [
    MessageStatus.sent,
    MessageStatus.failed,
    MessageStatus.cancelled,
    MessageStatus.interrupted,
  ]) {
    testWidgets('terminal unfinished visual shows source and copies: $status', (
      tester,
    ) async {
      const text = 'Before\n```ui\n{"type":"stats","private-canary":';
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      Future<void> pump(MessageStatus current) => tester.pumpWidget(
        createTestApp(
          overrides: [],
          child: Scaffold(
            body: TextBubble(
              message: buildTestMessage(content: text, status: current),
              isUser: false,
            ),
          ),
        ),
      );
      await pump(MessageStatus.streaming);
      expect(find.byType(UiBlockSkeleton), findsOneWidget);
      expect(logs.lines.join(), isNot(contains('incomplete_fence')));
      // Only status changes: the cached segmentation must be invalidated.
      await pump(status);
      await tester.pump();
      expect(find.byType(UiBlockSkeleton), findsNothing);
      expect(
        tester.widget<CodeBubble>(find.byType(CodeBubble)).code,
        contains('"private-canary":'),
      );
      expect(uiBlocksToPlainText(text, style: UiPlainTextStyle.plain), text);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=chat.block_validation.degraded'),
            contains('reason=incomplete_fence'),
            contains('errorCode=chat_preview_invalid'),
            contains('errorRuntimeType=FormatException'),
            contains('isStreaming=false'),
          ),
        ),
      );
      expect(logs.lines.join(), isNot(contains('private-canary')));
      await tester.pumpWidget(const SizedBox());
      await pump(status);
      expect(find.byType(UiBlockSkeleton), findsNothing);
      expect(find.byType(CodeBubble), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  }

  test('image detection cannot swallow a visual payload', () {
    const text =
        '```ui\n{"type":"stats","items":[{"label":"https://example.com/image.png","value":"safe"}]}\n```';
    expect(MessageBubble.extractImageUrl(text), isNull);
    expect(
      MessageBubble.extractImageUrl('https://example.com/image.png'),
      'https://example.com/image.png',
    );
  });

  testWidgets('plain markdown fast path passes the whole text once', (
    tester,
  ) async {
    const text = '  Hello **world**\n\n```dart\nprint(1);\n```\n';
    final calls = <String>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: UiAwareMarkdown(
          text: text,
          markdownBuilder: (text) {
            calls.add(text);
            return Text(text);
          },
        ),
      ),
    );
    expect(calls, [text]);
  });
  testWidgets('pending and invalid retain placeholder and raw source', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: UiAwareMarkdown(
            text: '```ui\nbad json\n```\n```ui\n{',
            isStreaming: true,
            markdownBuilder: Text.new,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(UiBlockSkeleton), findsOneWidget);
    expect(
      tester.widget<CodeBubble>(find.byType(CodeBubble)).code,
      'bad json\n',
    );
    expect(find.text("Couldn't display this visual"), findsOneWidget);
  });
  testWidgets('stable blocks keep local state when streaming tail grows', (
    tester,
  ) async {
    String text = 'Before\n\n```ui\n${uiBlockSources['steps']}\n```\n';
    final calls = <String>[];
    Future<void> pump() => tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: Scaffold(
          body: UiAwareMarkdown(
            text: text,
            markdownBuilder: (text) {
              calls.add(text);
              return Text(text);
            },
          ),
        ),
      ),
    );
    await pump();
    await tester.tap(find.byType(Checkbox).first);
    await tester.pump();
    final state = tester.state(find.byType(UiSteps));
    text += '\nAfter';
    await pump();
    expect(tester.state(find.byType(UiSteps)), same(state));
    expect(tester.widget<Checkbox>(find.byType(Checkbox).first).value, isTrue);
    expect(calls, contains('Before'));
    expect(calls, contains('After'));
  });
  testWidgets('streaming and saved answers have identical block order', (
    tester,
  ) async {
    final text = uiFixtureMessage;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          runtimeTurnStateProvider(1).overrideWithValue(
            AsyncData(
              RuntimeTurnState(
                conversationId: 1,
                active: true,
                runSyncId: 'visual-run',
                streamingText: text,
              ),
            ),
          ),
        ],
        child: const Scaffold(
          body: SingleChildScrollView(
            child: RuntimeV2StreamingAnswer(
              conversationId: 1,
              runSyncId: 'visual-run',
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final live = tester
        .widgetList<UiBlockView>(find.byType(UiBlockView))
        .map((w) => w.block.runtimeType)
        .toList();
    expect(live.length, 8);
    expect(
      tester
          .widgetList<UiBlockView>(find.byType(UiBlockView))
          .every((w) => w.onSend == null),
      isTrue,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: Scaffold(
          body: SingleChildScrollView(
            child: TextBubble.content(content: text, isUser: false),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      tester
          .widgetList<UiBlockView>(find.byType(UiBlockView))
          .map((w) => w.block.runtimeType),
      live,
    );
  });
  for (final user in [false, true]) {
    testWidgets('text-only and user content never render visuals user=$user', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [],
          child: Scaffold(
            body: TextBubble.content(
              content: '```ui\n${uiBlockSources['stats']}\n```',
              isUser: user,
              richContentPolicy: user
                  ? MessageTextRichContentPolicy.full
                  : MessageTextRichContentPolicy.textOnly,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(UiBlockView), findsNothing);
    });
  }
}
