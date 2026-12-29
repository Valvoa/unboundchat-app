// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/streaming_indicator.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  group('text layout guard', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('message bubbles render malformed and long tokens safely', (
      tester,
    ) async {
      final badSurrogate = String.fromCharCode(0xD83D);
      final longToken = 'x' * 640;
      final userMessage = buildTestMessage(
        id: 1,
        content: 'user $badSurrogate $longToken',
      );
      final assistantMessage = buildTestMessage(
        id: 2,
        role: MessageRole.assistant,
        content: 'assistant $badSurrogate $longToken',
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  TextBubble(message: userMessage, isUser: true),
                  TextBubble(message: assistantMessage, isUser: false),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.byType(TextBubble), findsNWidgets(2));
    });

    testWidgets('Hermes text-only markdown keeps long content inside layout', (
      tester,
    ) async {
      final badSurrogate = String.fromCharCode(0xD83D);
      final longToken = 'hermes' * 180;
      final message = buildTestMessage(
        id: 3,
        role: MessageRole.assistant,
        content: '**$badSurrogate$longToken**\n\n```mermaid\n$longToken\n```',
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: SizedBox(
              width: 320,
              child: SingleChildScrollView(
                child: SelectionArea(
                  child: TextBubble(
                    message: message,
                    isUser: false,
                    selectionOwnedByAncestor: true,
                    richContentPolicy: MessageTextRichContentPolicy.textOnly,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const ValueKey('hermes-rich-code-mermaid')),
        findsOneWidget,
      );
      expect(find.byType(SelectionArea), findsOneWidget);
    });

    testWidgets(
      'streaming indicator renders malformed and long tokens safely',
      (tester) async {
        final badSurrogate = String.fromCharCode(0xD83D);
        final longToken = 'y' * 640;

        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: SingleChildScrollView(
                child: StreamingIndicator(
                  streamingContent: 'stream $badSurrogate $longToken',
                  streamingThinkingContent: 'thinking $badSurrogate $longToken',
                  streamingModelId: 'openai/gpt-4o',
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(find.byType(StreamingIndicator), findsOneWidget);
      },
    );
  });
}
