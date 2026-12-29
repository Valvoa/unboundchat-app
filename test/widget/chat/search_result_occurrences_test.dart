// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_search_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import 'helpers/search_span_inspection.dart';

Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 40; i++) {
    await tester.pump(const Duration(milliseconds: 25));
  }
}

Finder get _field => find.descendant(
  of: find.byType(ConversationSearchBar),
  matching: find.byType(TextField),
);

void main() {
  setUp(() async {
    await initTestPreferences();
    AppLayoutClass.debugOverride = AppLayoutClass.phone;
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() {
    AppLayoutClass.debugOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
    SearchHighlightKey.clear();
  });

  for (final messageResult in [false, true]) {
    testWidgets(
      'global ${messageResult ? 'message' : 'conversation'} result opens find at its occurrence',
      (tester) async {
        final (:db, :overrides) = createTestOverrides();
        final chat = await insertTestConversation(db, title: 'Needle notes');
        await insertTestMessage(
          db,
          conversationId: chat.id,
          role: MessageRole.user,
          content: 'needle needle',
        );
        final second = await insertTestMessage(
          db,
          conversationId: chat.id,
          role: MessageRole.assistant,
          content: 'second needle needle',
        );
        final router = GoRouter(
          initialLocation: '/search',
          routes: [
            GoRoute(path: '/search', builder: (_, _) => const SearchScreen()),
            GoRoute(
              path: '/chat/:id',
              builder: (_, state) => ChatScreen(
                conversationId: int.parse(state.pathParameters['id']!),
                searchNavigationTarget: state.extra as SearchNavigationTarget?,
              ),
            ),
          ],
        );
        try {
          await tester.pumpWidget(
            ProviderScope(
              overrides: overrides,
              child: MaterialApp.router(
                routerConfig: router,
                theme: AppTheme.light,
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(
                    context,
                  ).copyWith(disableAnimations: true),
                  child: child!,
                ),
              ),
            ),
          );
          await _frames(tester);
          await tester.enterText(find.byType(TextField), 'needle');
          await tester.pump(const Duration(milliseconds: 350));
          await _frames(tester);
          if (messageResult) {
            await tester.tap(find.text('Messages').first);
            await _frames(tester);
            await tester.tap(
              find.textContaining('second needle', findRichText: true).first,
            );
          } else {
            await tester.tap(find.text('Conversations').first);
            await _frames(tester);
            await tester.tap(
              find.text('Needle notes', findRichText: true).first,
            );
          }
          await _frames(tester);
          expect(find.byType(ConversationSearchBar), findsOneWidget);
          expect(tester.widget<TextField>(_field).controller!.text, 'needle');
          expect(
            find.text(messageResult ? '3 of 4' : '1 of 4'),
            findsOneWidget,
          );
          final current = SearchHighlightKey.currentKey!.currentContext!;
          final bubble = current.findAncestorWidgetOfExactType<TextBubble>()!;
          expect(
            bubble.message!.id,
            messageResult ? second.id : isNot(second.id),
          );
          router.pop();
          await _frames(tester);
          expect(find.byType(SearchScreen), findsOneWidget);
          expect(find.text('needle'), findsOneWidget);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await _frames(tester);
          router.dispose();
          await db.close();
        }
      },
    );
  }

  testWidgets('legacy message-and-query arguments keep the selected message', (
    tester,
  ) async {
    final (:db, :overrides) = createTestOverrides();
    final chat = await insertTestConversation(db);
    await insertTestMessage(
      db,
      conversationId: chat.id,
      content: 'first needle',
    );
    final selected = await insertTestMessage(
      db,
      conversationId: chat.id,
      content: 'second needle',
    );
    try {
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: ChatScreen(
            conversationId: chat.id,
            scrollToMessageId: selected.id,
            highlightSearchQuery: 'needle',
          ),
        ),
      );
      await _frames(tester);
      expect(find.text('2 of 2'), findsOneWidget);
      final bubble = SearchHighlightKey.currentKey!.currentContext!
          .findAncestorWidgetOfExactType<TextBubble>()!;
      expect(bubble.message!.id, selected.id);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await _frames(tester);
      await db.close();
    }
  });

  testWidgets(
    'a routed raw range keeps the later rendered occurrence current',
    (tester) async {
      final (:db, :overrides) = createTestOverrides();
      final chat = await insertTestConversation(db);
      const content = '**needle** before the second needle';
      final message = await insertTestMessage(
        db,
        conversationId: chat.id,
        role: MessageRole.assistant,
        content: content,
      );
      try {
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: ChatScreen(
              conversationId: chat.id,
              searchNavigationTarget: SearchNavigationTarget(
                conversationId: chat.id,
                messageId: message.id,
                query: 'needle',
                contentRange: const SearchTextRange(start: 29, end: 35),
              ),
            ),
          ),
        );
        await _frames(tester);
        expect(find.text('2 of 2'), findsOneWidget);
        final bubble = SearchHighlightKey.currentKey!.currentContext!
            .findAncestorWidgetOfExactType<TextBubble>()!;
        expect(bubble.highlightRange!.start, 25);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _frames(tester);
        await db.close();
      }
    },
  );

  testWidgets('plain-text layout keeps the current range on the visible word', (
    tester,
  ) async {
    final (:db, :overrides) = createTestOverrides();
    final chat = await insertTestConversation(db);
    final content = '${'x' * 600}\r\nneedle';
    await insertTestMessage(
      db,
      conversationId: chat.id,
      role: MessageRole.user,
      content: content,
    );
    try {
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: ChatScreen(
            conversationId: chat.id,
            searchNavigationTarget: SearchNavigationTarget(
              conversationId: chat.id,
              query: 'needle',
            ),
          ),
        ),
      );
      await _frames(tester);
      expect(find.text('1 of 1'), findsOneWidget);
      final marks = searchSpans(tester, 'needle');
      expect(marks, hasLength(1));
      final paragraph = find.byWidgetPredicate(
        (widget) =>
            widget is RichText && widget.text.toPlainText().contains('needle'),
      );
      final shown = tester.widget<RichText>(paragraph).text.toPlainText();
      final bubble = SearchHighlightKey.currentKey!.currentContext!
          .findAncestorWidgetOfExactType<TextBubble>()!;
      expect(bubble.highlightRange!.start, shown.indexOf('needle'));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await _frames(tester);
      await db.close();
    }
  });

  testWidgets('find reveals a line below the fold in a long message', (
    tester,
  ) async {
    final (:db, :overrides) = createTestOverrides();
    final chat = await insertTestConversation(db);
    final content =
        'needle near top\n${List.filled(100, 'Earlier line.').join('\n')}\nneedle below fold\n${List.filled(50, 'Later line.').join('\n')}';
    await insertTestMessage(
      db,
      conversationId: chat.id,
      role: MessageRole.assistant,
      content: content,
    );
    for (var i = 0; i < 15; i++) {
      await insertTestMessage(
        db,
        conversationId: chat.id,
        content: 'later reply $i',
      );
    }
    try {
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: ChatScreen(
            conversationId: chat.id,
            searchNavigationTarget: SearchNavigationTarget(
              conversationId: chat.id,
              query: 'needle',
            ),
          ),
        ),
      );
      await _frames(tester);
      expect(find.byType(ConversationSearchBar), findsOneWidget);
      expect(find.text('1 of 2'), findsOneWidget);
      await tester.tap(find.byTooltip('Next match'));
      await _frames(tester);
      expect(find.text('2 of 2'), findsOneWidget);
      final paragraphFinder = find.descendant(
        of: find.byType(TextBubble),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is RichText &&
              widget.text.toPlainText().contains('needle below fold'),
        ),
      );
      final paragraph = tester.renderObject<RenderParagraph>(paragraphFinder);
      final start = paragraph.text.toPlainText().lastIndexOf('needle');
      final box = paragraph
          .getBoxesForSelection(
            TextSelection(baseOffset: start, extentOffset: start + 6),
          )
          .first;
      final top = paragraph.localToGlobal(Offset(box.left, box.top)).dy;
      expect(
        top,
        greaterThanOrEqualTo(
          tester.getRect(find.byType(ConversationSearchBar)).bottom,
        ),
      );
      final list = tester.widget<ChatMessageList>(find.byType(ChatMessageList));
      expect(
        top + box.bottom - box.top,
        lessThan(
          tester.getRect(find.byType(ChatMessageList)).bottom -
              list.composerHeight,
        ),
      );
      final scrollable = Scrollable.of(tester.element(paragraphFinder));
      final pixels = scrollable.position.pixels;
      await tester.tap(
        find
            .descendant(
              of: find.byType(ConversationSearchBar),
              matching: find.byType(IconButton),
            )
            .last,
      );
      await _frames(tester);
      expect(scrollable.position.pixels, closeTo(pixels, 1));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await _frames(tester);
      await db.close();
    }
  });
}
