// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/search_highlighted_text.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/conversation_list_port.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

Future<void> _withSearch(
  WidgetTester tester, {
  required MockConversationRepository conversations,
  List<MessageSearchResult> results = const [],
  required Future<void> Function(ProviderContainer container) body,
}) async {
  final (:overrides, :db) = createTestOverrides();
  // Keep the controlled mock repository and its list feed in the same fixture.
  final listPort = ListPort();
  final messages = MockMessageRepository();
  when(() => messages.searchMessages(any())).thenAnswer((_) async => results);
  try {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          conversationListPortProvider.overrideWithValue(listPort),
          conversationRepositoryProvider.overrideWithValue(conversations),
          messageRepositoryProvider.overrideWithValue(messages),
        ],
        child: const SearchScreen(),
      ),
    );
    await tester.pump();
    await body(
      ProviderScope.containerOf(tester.element(find.byType(TextField))),
    );
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    await listPort.updates.close();
    await db.close();
  }
}

void main() {
  setUp(() async {
    await initTestPreferences();
    AppLayoutClass.debugOverride = AppLayoutClass.phone;
  });
  tearDown(() => AppLayoutClass.debugOverride = null);

  testWidgets('global snippets render Markdown before highlighting', (
    tester,
  ) async {
    final repo = MockConversationRepository();
    when(() => repo.searchConversations(any())).thenAnswer((_) async => []);
    const raw = 'Read **important words** at [the guide](https://hidden.test).';
    await _withSearch(
      tester,
      conversations: repo,
      results: [
        MessageSearchResult(
          message: buildTestMessage(content: raw, role: MessageRole.assistant),
          conversationId: 1,
          conversationTitle: 'Guide chat',
          snippet: const SearchSnippet(
            text: raw,
            ranges: [SearchTextRange(start: 7, end: 16)],
          ),
        ),
      ],
      body: (_) async {
        await tester.enterText(find.byType(TextField), 'important words');
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pumpAndSettle();
        final snippet = tester.widget<SearchHighlightedText>(
          find.byType(SearchHighlightedText),
        );
        expect(snippet.text, 'Read important words at the guide.');
        expect(
          snippet.ranges.map(
            (hit) => snippet.text.substring(hit.start, hit.end),
          ),
          ['important words'],
        );
      },
    );
  });

  testWidgets('global search drops hidden URL and syntax hits', (tester) async {
    final repo = MockConversationRepository();
    when(() => repo.searchConversations(any())).thenAnswer((_) async => []);
    await _withSearch(
      tester,
      conversations: repo,
      results: [
        MessageSearchResult(
          message: buildTestMessage(
            content:
                '**guide** [label](https://hidden.test) ![picture](https://image.test)',
            role: MessageRole.assistant,
          ),
          conversationId: 1,
          conversationTitle: 'Guide chat',
        ),
      ],
      body: (_) async {
        for (final query in ['hidden.test', 'image.test', '**']) {
          await tester.enterText(find.byType(TextField), query);
          await tester.pump(const Duration(milliseconds: 350));
          await tester.pumpAndSettle();
          expect(
            find.byType(SearchHighlightedText),
            findsNothing,
            reason: query,
          );
        }
      },
    );
  });

  testWidgets(
    'editing a query immediately retires displayed previous results',
    (tester) async {
      final repo = MockConversationRepository();
      when(() => repo.searchConversations(any())).thenAnswer(
        (_) async => [buildTestConversation(title: 'Alpha previous result')],
      );
      await _withSearch(
        tester,
        conversations: repo,
        body: (_) async {
          await tester.enterText(find.byType(TextField), 'Alpha');
          await tester.pump(const Duration(milliseconds: 350));
          await tester.pumpAndSettle();
          expect(find.byType(SearchHighlightedText), findsOneWidget);
          await tester.enterText(find.byType(TextField), 'Beta');
          await tester.pump();
          expect(find.byType(SearchHighlightedText), findsNothing);
        },
      );
    },
  );

  testWidgets(
    'old search cannot publish inside its successor debounce window',
    (tester) async {
      final old = Completer<List<Conversation>>();
      final repo = MockConversationRepository();
      when(
        () => repo.searchConversations('Alpha'),
      ).thenAnswer((_) => old.future);
      when(() => repo.searchConversations('Beta')).thenAnswer((_) async => []);
      await _withSearch(
        tester,
        conversations: repo,
        body: (_) async {
          await tester.enterText(find.byType(TextField), 'Alpha');
          await tester.pump(const Duration(milliseconds: 350));
          verify(() => repo.searchConversations('Alpha')).called(1);
          await tester.enterText(find.byType(TextField), 'Beta');
          old.complete([
            buildTestConversation(title: 'Alpha stale completion'),
          ]);
          await tester.pump();
          await tester.pump();
          expect(find.byType(SearchHighlightedText), findsNothing);
        },
      );
    },
  );

  testWidgets('old completion cannot clear a newer pending search spinner', (
    tester,
  ) async {
    final old = Completer<List<Conversation>>();
    final current = Completer<List<Conversation>>();
    final repo = MockConversationRepository();
    when(() => repo.searchConversations('Alpha')).thenAnswer((_) => old.future);
    when(
      () => repo.searchConversations('Beta'),
    ).thenAnswer((_) => current.future);
    try {
      await _withSearch(
        tester,
        conversations: repo,
        body: (_) async {
          await tester.enterText(find.byType(TextField), 'Alpha');
          await tester.pump(const Duration(milliseconds: 350));
          await tester.enterText(find.byType(TextField), 'Beta');
          await tester.pump(const Duration(milliseconds: 350));
          verify(() => repo.searchConversations('Beta')).called(1);
          old.complete([]);
          await tester.pump();
          await tester.pump();
          expect(find.byType(CircularProgressIndicator), findsOneWidget);
          current.complete([
            buildTestConversation(title: 'Beta current result'),
          ]);
          await tester.pump();
          await tester.pumpAndSettle();
          expect(
            find.textContaining('Beta current result', findRichText: true),
            findsWidgets,
          );
          expect(find.byType(CircularProgressIndicator), findsNothing);
        },
      );
    } finally {
      if (!old.isCompleted) old.complete([]);
      if (!current.isCompleted) current.complete([]);
      await tester.pump();
    }
  });

  testWidgets('clearing a query removes its pending spinner immediately', (
    tester,
  ) async {
    final pending = Completer<List<Conversation>>();
    final repo = MockConversationRepository();
    when(
      () => repo.searchConversations(any()),
    ).thenAnswer((_) => pending.future);
    try {
      await _withSearch(
        tester,
        conversations: repo,
        body: (_) async {
          await tester.enterText(find.byType(TextField), 'Alpha');
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.byType(CircularProgressIndicator), findsOneWidget);
          await tester.enterText(find.byType(TextField), '');
          await tester.pump();
          expect(find.byType(CircularProgressIndicator), findsNothing);
        },
      );
    } finally {
      if (!pending.isCompleted) pending.complete([]);
      await tester.pump();
    }
  });

  testWidgets(
    'recent committed queries retire across account and Guest changes',
    (tester) async {
      final repo = MockConversationRepository();
      when(() => repo.searchConversations(any())).thenAnswer((_) async => []);
      await _withSearch(
        tester,
        conversations: repo,
        body: (container) async {
          await tester.enterText(
            find.byType(TextField),
            'Only account A knows',
          );
          await tester.testTextInput.receiveAction(TextInputAction.done);
          await tester.enterText(find.byType(TextField), '');
          await tester.pump(const Duration(milliseconds: 350));
          expect(
            find.byWidgetPredicate(
              (widget) =>
                  widget is PillChip && widget.label == 'Only account A knows',
            ),
            findsOneWidget,
          );
          final identity = container.read(localDataIdentityProvider.notifier);
          identity.setForTesting(
            LocalDataIdentity.authenticated('synthetic-B'),
          );
          await tester.pump();
          expect(
            find.byWidgetPredicate(
              (widget) =>
                  widget is PillChip && widget.label == 'Only account A knows',
            ),
            findsNothing,
          );
          identity.setForTesting(const LocalDataIdentity.guest());
          await tester.pump();
          expect(
            find.byWidgetPredicate(
              (widget) =>
                  widget is PillChip && widget.label == 'Only account A knows',
            ),
            findsNothing,
          );
        },
      );
    },
  );

  testWidgets('retired identity search never paints after an A-B-A change', (
    tester,
  ) async {
    final pending = Completer<List<Conversation>>();
    final repo = MockConversationRepository();
    when(
      () => repo.searchConversations(any()),
    ).thenAnswer((_) => pending.future);
    await _withSearch(
      tester,
      conversations: repo,
      body: (container) async {
        await tester.enterText(find.byType(TextField), 'Alpha');
        await tester.pump(const Duration(milliseconds: 350));
        final identity = container.read(localDataIdentityProvider.notifier);
        identity.setForTesting(LocalDataIdentity.authenticated('synthetic-B'));
        await tester.pump();
        identity.setForTesting(const LocalDataIdentity.guest());
        await tester.pump();
        pending.complete([
          buildTestConversation(title: 'Alpha retired identity'),
        ]);
        await tester.pump();
        await tester.pump();
        expect(find.byType(SearchHighlightedText), findsNothing);
      },
    );
  });
}
