// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_source_chips.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/citation_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_links_section.dart';

import '../../helpers/test_app.dart';

void main() {
  for (final body in [
    '```bash\ncurl https://example.com/guide\n```',
    'Use `https://example.com/guide` in code.',
  ]) {
    testWidgets('a code-only URL keeps its stored source control: $body', (
      tester,
    ) async {
      final citation = Citation(
        id: 1,
        messageId: 1,
        url: 'https://example.com/guide',
        createdAt: DateTime(2026),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            messageCitationsProvider(
              1,
            ).overrideWithValue(AsyncData([citation])),
          ],
          child: Scaffold(
            body: CitationSection(
              messageId: 1,
              webSearchUsed: true,
              messageContent: body,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('example.com'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
    });
  }

  testWidgets('a hostless source keeps its readable title', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: GptMarkdown(
            '[1] [Official guide](https:///bad)',
            components: [MarkdownSourceListMd()],
          ),
        ),
      ),
    );
    expect(find.text('Official guide'), findsOneWidget);
  });

  testWidgets('source pills keep numbers and open once inside selection', (
    tester,
  ) async {
    final opened = <String>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: Scaffold(
          body: SelectionArea(
            child: GptMarkdown(
              '[7] [Official guide](https://example.com)\n[8] [Same guide](https://example.com)',
              components: [MarkdownSourceListMd()],
              onLinkTap: (url, title) => opened.add(url),
            ),
          ),
        ),
      ),
    );
    expect(find.text('example.com'), findsOneWidget);
    expect(find.text('7'), findsOneWidget);
    expect(find.text('8'), findsNothing);
    await tester.tap(find.text('example.com'));
    await tester.pump();
    expect(opened, ['https://example.com']);
  });

  setUp(initTestPreferences);
  testWidgets('inline source links do not get another Links panel', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: MessageLinksSection(
            messageContent: '[1] [Guide](https://example.com/guide)',
          ),
        ),
      ),
    );
    expect(find.text('Links'), findsNothing);
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: MessageLinksSection(
            messageContent: 'Try https://example.com/guide',
          ),
        ),
      ),
    );
    expect(find.text('Links'), findsOneWidget);
  });
  testWidgets('numbered bare sources do not get another Links panel', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: MessageLinksSection(
            messageContent:
                '[1] https://example.com/guide\n[2] https://other.example/guide',
          ),
        ),
      ),
    );
    expect(find.text('Links'), findsNothing);
  });
  testWidgets('code URLs never create source controls', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: MessageLinksSection(
            messageContent: '```shell\ncurl https://example.com\n```',
          ),
        ),
      ),
    );
    expect(find.text('Links'), findsNothing);
  });
  testWidgets(
    'stored chips show each new source once with its original number',
    (tester) async {
      Citation source(int id, String url) =>
          Citation(id: id, messageId: 1, url: url, createdAt: DateTime(2026));
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            messageCitationsProvider(1).overrideWithValue(
              AsyncData([
                source(1, 'https://example.com/guide'),
                source(2, 'https://other.example/guide'),
                source(3, 'https://other.example/guide'),
              ]),
            ),
          ],
          child: const Scaffold(
            body: CitationSection(
              messageId: 1,
              webSearchUsed: true,
              messageContent: '[Guide](https://example.com/guide)',
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('example.com'), findsNothing);
      expect(find.text('other.example'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);
    },
  );
}
