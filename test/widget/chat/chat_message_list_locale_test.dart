// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:mocktail/mocktail.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';

import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_tech_info_sheet.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_day.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/conversation_list_port.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  final now = DateTime(2026, 9, 18, 15);
  final monday = DateTime(2026, 9, 14, 14, 35);
  final old = DateTime(2026, 9, 6, 14, 35);
  late AppDatabase db;
  late List<Override> overrides;
  late ChatScrollController scroll;

  setUp(() async {
    await initTestPreferences();
    final fixture = createTestOverrides();
    db = fixture.db;
    overrides = [
      ...fixture.overrides,
      ...streamOverrides(),
      chatNowProvider.overrideWithValue(now),
    ];
    scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
  });

  tearDown(() async {
    scroll.dispose();
    await db.close();
  });

  Widget subject(Locale locale, List<DateTime> dates) => createTestApp(
    locale: locale,
    overrides: overrides,
    child: Scaffold(
      body: ChatMessageList(
        messages: [
          for (var i = 0; i < dates.length; i++)
            buildTestMessage(id: i + 1, createdAt: dates[i]),
        ],
        conversationId: null,
        scroll: scroll,
        highlightQuery: null,
        searchNavigationTarget: null,
        onMessagesComputed: (_) {},
        onTapImage: (_) {},
        onRetryFailedAssistant: (_) {},
        onDeleteMessage: (_) async {},
        onRegenerateAssistant: (_) {},
        onEditUserMessage: (_) {},
        historyActionsEnabled: false,
        onRefineResearch: (_, _) {},
        onResumeAgentRun: (_, _) async {},
      ),
    ),
  );

  Future<void> pump(
    WidgetTester tester,
    Locale locale,
    List<DateTime> dates,
  ) async {
    await tester.pumpWidget(subject(locale, dates));
    await tester.pumpAndSettle();
  }

  testWidgets('German separator uses the active app locale', (tester) async {
    await pump(tester, const Locale('de'), [old, monday]);
    expect(find.text('MONTAG'), findsOneWidget);
    expect(find.text('MONDAY'), findsNothing);
  });

  testWidgets('weekday changes when the app locale switches', (tester) async {
    await pump(tester, const Locale('en'), [old, monday]);
    expect(find.text('MONDAY'), findsOneWidget);
    final element = tester.element(find.byType(ChatMessageList));
    await pump(tester, const Locale('de'), [old, monday]);
    expect(tester.element(find.byType(ChatMessageList)), same(element));
    expect(find.text('MONTAG'), findsOneWidget);
    expect(find.text('MONDAY'), findsNothing);
  });

  testWidgets('full date changes when the app locale switches', (tester) async {
    await pump(tester, const Locale('en'), [old]);
    expect(find.text('SEP 6, 2026'), findsOneWidget);
    await pump(tester, const Locale('de'), [old]);
    expect(find.text('6. SEPT. 2026'), findsOneWidget);
    expect(find.text('SEP 6, 2026'), findsNothing);
  });

  testWidgets('today and yesterday keep the German translations', (
    tester,
  ) async {
    final l10n = lookupAppLocalizations(const Locale('de'));
    await pump(tester, const Locale('de'), [
      now.subtract(const Duration(days: 1)),
      now,
    ]);
    expect(find.text(l10n.today.toUpperCase()), findsOneWidget);
    expect(find.text(l10n.yesterday.toUpperCase()), findsOneWidget);
  });

  testWidgets('three messages across two days have two separators', (
    tester,
  ) async {
    await pump(tester, const Locale('de'), [
      monday,
      monday.add(const Duration(minutes: 1)),
      now,
    ]);
    expect(find.byType(HermesMessageDay), findsNWidgets(2));
    expect(
      tester
          .widgetList<HermesMessageDay>(find.byType(HermesMessageDay))
          .map((separator) => separator.date),
      unorderedEquals([monday, now]),
    );
  });

  testWidgets('message bubble time switches to German 24 hour form', (
    tester,
  ) async {
    await pump(tester, const Locale('en'), [monday]);
    expect(find.textContaining('2:35'), findsOneWidget);
    await pump(tester, const Locale('de'), [monday]);
    expect(find.text('14:35'), findsOneWidget);
    expect(find.textContaining('PM'), findsNothing);
  });

  testWidgets('technical info dates follow the app locale', (tester) async {
    final conversation = buildTestConversation(
      createdAt: old,
      updatedAt: monday,
    );
    overrides = [
      ...overrides,
      conversationProvider(1).overrideWith((_) async => conversation),
      conversationStatsProvider(1).overrideWith(
        (_) async => ConversationStats(
          messageCount: 0,
          userMessages: 0,
          assistantMessages: 0,
          totalPromptTokens: 0,
          totalCompletionTokens: 0,
          totalCost: 0,
          webSearchUsed: false,
          searchCost: 0,
        ),
      ),
    ];
    Widget sheet(Locale locale) => createTestApp(
      locale: locale,
      overrides: overrides,
      child: const Scaffold(body: ConversationTechInfoSheet(conversationId: 1)),
    );
    await tester.pumpWidget(sheet(const Locale('en')));
    await tester.pumpAndSettle();
    expect(find.textContaining('Sep 6, 2026'), findsOneWidget);
    await tester.pumpWidget(sheet(const Locale('de')));
    await tester.pumpAndSettle();
    expect(find.text('6. Sept. 2026 14:35'), findsOneWidget);
    expect(find.text('14. Sept. 2026 14:35'), findsOneWidget);
  });

  testWidgets('search result dates and times follow the app locale', (
    tester,
  ) async {
    // This locale fixture supplies mock search rows through the legacy list seam.
    final listPort = ListPort();
    addTearDown(listPort.updates.close);
    final conversations = MockConversationRepository();
    final messages = MockMessageRepository();
    when(
      () => conversations.searchConversations('Test'),
    ).thenAnswer((_) async => [buildTestConversation(updatedAt: old)]);
    when(() => messages.searchMessages('Test')).thenAnswer(
      (_) async => [
        MessageSearchResult(
          message: buildTestMessage(createdAt: monday),
          conversationId: 1,
          conversationTitle: 'Test Conversation',
        ),
      ],
    );
    overrides = [
      ...overrides,
      conversationListPortProvider.overrideWithValue(listPort),
      conversationRepositoryProvider.overrideWithValue(conversations),
      messageRepositoryProvider.overrideWithValue(messages),
    ];
    Widget search(Locale locale) => createTestApp(
      locale: locale,
      overrides: overrides,
      child: const SearchScreen(),
    );
    await tester.pumpWidget(search(const Locale('en')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Test');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.text('Sep 6'), findsOneWidget);
    expect(find.text('· 14:35'), findsOneWidget);
    await tester.pumpWidget(search(const Locale('de')));
    await tester.pumpAndSettle();
    expect(find.text('6. Sept.'), findsOneWidget);
    expect(find.text('· 14:35'), findsOneWidget);
    // Hm uses a dot in Finnish, so this also detects a missing locale
    // argument in the search message timestamp (en/de both use a colon).
    await tester.pumpWidget(search(const Locale('fi')));
    await tester.pumpAndSettle();
    expect(find.text('· 14.35'), findsOneWidget);
  });
}
