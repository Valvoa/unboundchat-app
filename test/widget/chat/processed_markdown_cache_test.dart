// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/hermes_tool_activity.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/processed_markdown_cache.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    ProcessedMarkdownCache.shared.clear();
  });
  tearDown(() => ProcessedMarkdownCache.shared.clear());

  testWidgets('bubble instances reuse exact prepared text and fence edits', (
    tester,
  ) async {
    final message = buildTestMessage(
      id: 81,
      role: MessageRole.assistant,
      content: '**Old answer**\n\n- First\n- Second',
    );
    Future<void> mount(String key, {String? content}) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: TextBubble(
              key: ValueKey(key),
              message: message,
              contentOverride: content,
              isUser: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await mount('first');
    expect(ProcessedMarkdownCache.shared.length, 1);
    final bytes = ProcessedMarkdownCache.shared.bytes;
    await mount('remounted');
    expect(ProcessedMarkdownCache.shared.length, 1);
    expect(ProcessedMarkdownCache.shared.bytes, bytes);
    await mount('edited', content: '**Edited answer**');
    expect(ProcessedMarkdownCache.shared.length, 2);
    expect(
      find.textContaining('Edited answer', findRichText: true),
      findsWidgets,
    );
  });

  testWidgets('Hermes warms authenticated user Markdown offscreen', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesMessageHistory(
            controller: controller,
            messages: const [],
            richMessages: [
              for (var id = 1; id <= 60; id++)
                markdownMessage(id, 'user', role: MessageRole.user),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(ProcessedMarkdownCache.shared.length, 60);
  });

  testWidgets('Hermes warms offscreen tool prose before rows mount', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    final messages = [
      for (var id = 1; id <= 60; id++)
        markdownMessage(
          id,
          '',
          body:
              '🔎 web_search()\n\nFound useful results for example $id.'
                  '\n\n**Summary:** this is representative fixture text.\n' *
              4,
        ),
    ];
    final expected = <(int, String)>{};
    for (final entry in messages) {
      expected.add((entry.message.id, entry.message.content));
      final activity = parseHermesToolActivity(entry.message.content)!;
      for (final part
          in activity.segments.whereType<HermesToolProseSegment>()) {
        expected.add((entry.message.id, part.text));
      }
    }
    expect(expected.length, greaterThan(messages.length));
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesMessageHistory(
            controller: controller,
            messages: const [],
            richMessages: messages,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(ProcessedMarkdownCache.shared.length, expected.length);
  });

  testWidgets('Hermes warms loaded offscreen bodies and replacement pages', (
    tester,
  ) async {
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    Future<void> mount(String suffix) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: HermesMessageHistory(
              controller: controller,
              messages: const [],
              richMessages: [
                for (var id = 1; id <= 40; id++)
                  // The helper below makes authenticated Markdown fixtures.
                  markdownMessage(id, suffix),
              ],
            ),
          ),
        ),
      );
      await tester.pump(Duration.zero);
      await tester.pumpAndSettle();
    }

    await mount('first');
    expect(ProcessedMarkdownCache.shared.length, 40);
    await mount('edited');
    expect(ProcessedMarkdownCache.shared.length, 80);
  });
}

HermesConversationMessage markdownMessage(
  int id,
  String suffix, {
  String? body,
  MessageRole role = MessageRole.assistant,
}) => HermesConversationMessage(
  message: buildTestMessage(
    id: id,
    role: role,
    content: body ?? '## Answer $id $suffix\n\nA **rich** reply.',
  ),
  textFormat: HermesTextFormat.markdown,
  reply: null,
  reactions: const [],
  relayBinding: null,
);
