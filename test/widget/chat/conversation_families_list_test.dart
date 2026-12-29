// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_family_rows.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_list_item_row.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_provider_overrides.dart';
import 'conversation_families_fixtures.dart';

const _parentSemantic = '$familyParentTitle, 3 threads from the agent';

Future<ProviderContainer> _mount(
  WidgetTester tester,
  List<ConversationListItem> Function() rows, {
  bool desktop = false,
  SidebarFilter filter = const SidebarAllChats(),
  int? selected,
  ValueChanged<int>? onSelect,
  double textScale = 1,
  Locale locale = const Locale('en'),
}) async {
  final device = desktop
      ? DesignGoldenFormFactor.desktop
      : DesignGoldenFormFactor.mobile;
  prepareDesignGoldenViewport(tester, device);
  final (:overrides, :db) = createTestOverrides();
  addTearDown(db.close);
  await pumpDesignGolden(
    tester,
    brightness: Brightness.light,
    formFactor: device,
    tickerModeEnabled: true,
    textScale: textScale,
    locale: locale,
    overrides: [
      ...overrides,
      cachedAgentProfilesProvider.overrideWithValue(const {}),
      ...streamOverrides(
        conversations: const [],
        conversationsWithoutFolder: const [],
        settled: true,
        visibleItems: rows,
      ),
      chatNowProvider.overrideWithValue(familiesNow),
      chatEngineCatalogProvider.overrideWith(
        (_) => Stream.value(const ChatEngineCatalog(agents: [])),
      ),
    ],
    home: !desktop
        ? const ConversationsListScreen()
        : Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: Align(
                alignment: AlignmentDirectional.centerStart,
                child: SizedBox(
                  width: 280,
                  child: ChatSidebar(
                    selectedConversationId: selected,
                    filter: filter,
                    onSelectConversation: onSelect ?? (_) {},
                    onNewChat: () {},
                    onOpenSearch: () {},
                    onOpenSettings: () {},
                    onOpenSyncSettings: () {},
                    onFilterChanged: (_) {},
                  ),
                ),
              ),
            ),
          ),
  );
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(
    tester.element(
      find.byType(desktop ? ChatSidebar : ConversationsListScreen),
    ),
  );
}

// Unmounting inside the body lets drift close its watchers before the
// pending-timer check.
void _testWidgets(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(name, (tester) async {
      await body(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });

double _rowHeight(WidgetTester tester, String title) => tester
    .getSize(
      find.ancestor(
        of: find.text(title),
        matching: find.byType(ConversationListItemRow),
      ),
    )
    .height;

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  _testWidgets(
    'three agent threads named like their parent show as one family with date titles',
    (tester) async {
      await _mount(tester, () => familyFixture(threads: 3));
      // The parent's title is on screen once: the threads show their dates.
      expect(find.text(familyParentTitle), findsOneWidget);
      final dates = [
        'Thread · Wed, Nov 18',
        'Thread · Tue, Nov 17',
        'Thread · Mon, Nov 16',
      ];
      var above = tester.getTopLeft(find.text(familyParentTitle)).dy;
      for (final date in dates) {
        expect(find.text(date), findsOneWidget);
        final y = tester.getTopLeft(find.text(date)).dy;
        expect(y, greaterThan(above));
        above = y;
      }
      expect(find.byType(ConversationThreadLeading), findsNWidgets(3));
      expect(find.byType(ConversationEarlierThreadsRow), findsNothing);
    },
  );

  _testWidgets('thread, parent and toggle rows announce their family', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _mount(tester, () => familyFixture(unreadThread: true));
    // The title owns tap, long press and the custom row actions.
    final thread = tester
        .getSemantics(
          find.bySemanticsLabel(
            'Thread · Wed, Nov 18, thread from the agent in '
            '$familyParentTitle, Unread messages',
          ),
        )
        .getSemanticsData();
    expect(thread.flagsCollection.isButton, isTrue);
    expect(thread.hasAction(SemanticsAction.tap), isTrue);
    expect(thread.hasAction(SemanticsAction.longPress), isTrue);
    expect(thread.customSemanticsActionIds, isNotEmpty);
    expect(
      find.bySemanticsLabel('$familyParentTitle, 30 threads from the agent'),
      findsOneWidget,
    );
    final toggle = find.bySemanticsLabel('Show 28 earlier threads');
    expect(
      tester.getSemantics(toggle),
      matchesSemantics(
        label: 'Show 28 earlier threads',
        onTapHint: 'Threads in $familyParentTitle',
        isButton: true,
        hasTapAction: true,
        hasExpandedState: true,
        isExpanded: false,
      ),
    );
    await tester.tap(find.byType(ConversationEarlierThreadsRow));
    await tester.pumpAndSettle();
    expect(
      tester.getSemantics(find.bySemanticsLabel('Hide earlier threads')),
      matchesSemantics(
        label: 'Hide earlier threads',
        onTapHint: 'Threads in $familyParentTitle',
        isButton: true,
        hasTapAction: true,
        hasExpandedState: true,
        isExpanded: true,
      ),
    );
    // The first earlier thread follows the toggle, which kept its place.
    expect(
      tester.getTopLeft(find.text('Thread · Mon, Nov 16')).dy,
      greaterThan(tester.getTopLeft(find.text('Hide earlier threads')).dy),
    );
    semantics.dispose();
  });

  _testWidgets('a parent row reads its thread count after the title', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _mount(tester, () => familyFixture(threads: 3));
    expect(find.bySemanticsLabel(_parentSemantic), findsOneWidget);
    semantics.dispose();
  });

  for (final scale in [1.0, 2.0]) {
    _testWidgets(
      'thread and toggle rows are at least 44 px at text scale $scale',
      (tester) async {
        await _mount(tester, familyFixture, textScale: scale);
        final list = find
            .descendant(
              of: find.byType(CustomScrollView),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.text('Thread · Tue, Nov 17'),
          40,
          scrollable: list,
        );
        expect(
          _rowHeight(tester, 'Thread · Tue, Nov 17'),
          greaterThanOrEqualTo(AppLayout.hitTarget),
        );
        await tester.scrollUntilVisible(
          find.byType(ConversationEarlierThreadsRow),
          40,
          scrollable: list,
        );
        expect(
          tester.getSize(find.byType(ConversationEarlierThreadsRow)).height,
          greaterThanOrEqualTo(AppLayout.hitTarget),
        );
      },
    );
  }

  _testWidgets('dense sidebar thread and toggle rows are at least 44 px', (
    tester,
  ) async {
    await _mount(tester, familyFixture, desktop: true);
    expect(
      _rowHeight(tester, 'Thread · Wed, Nov 18'),
      greaterThanOrEqualTo(AppLayout.hitTarget),
    );
    expect(
      tester.getSize(find.byType(ConversationEarlierThreadsRow)).height,
      greaterThanOrEqualTo(AppLayout.hitTarget),
    );
  });

  _testWidgets('renaming the parent refreshes its thread rows', (tester) async {
    var parentTitle = familyParentTitle;
    final container = await _mount(
      tester,
      () => [
        for (final item in familyFixture(threads: 1))
          item.localConversationId == familyParentId
              ? familyItem(
                  familyParentId,
                  parentTitle,
                  minutesAgo: 60 * 24 * 40,
                  origin: ConversationListOrigin.user,
                )
              : item,
      ],
    );
    expect(find.text('Thread · Wed, Nov 18'), findsOneWidget);
    parentTitle = 'Evening digest';
    container.invalidate(visibleConversationListViewProvider);
    await tester.pumpAndSettle();
    expect(find.text('Thread · Wed, Nov 18'), findsNothing);
    expect(find.text('Evening digest'), findsOneWidget);
    expect(find.text(familyParentTitle), findsOneWidget);
  });

  _testWidgets('a selected old thread stays visible in the collapsed sidebar', (
    tester,
  ) async {
    await _mount(tester, familyFixture, desktop: true, selected: 120);
    expect(find.text('Thread · Thu, Oct 29'), findsOneWidget);
    expect(find.text('Show 27 earlier threads'), findsOneWidget);
  });

  _testWidgets('a thread row opens its chat like any row', (tester) async {
    int? opened;
    await _mount(
      tester,
      familyFixture,
      desktop: true,
      onSelect: (id) => opened = id,
    );
    await tester.tap(find.text('Thread · Tue, Nov 17'));
    await tester.pumpAndSettle();
    expect(opened, 101);
  });

  _testWidgets(
    'archived threads stay flat with the marker and their own title',
    (tester) async {
      await _mount(
        tester,
        () => [
          familyItem(
            familyParentId,
            familyParentTitle,
            minutesAgo: 900,
            origin: ConversationListOrigin.user,
            archived: true,
          ),
          familyItem(
            100,
            familyParentTitle,
            minutesAgo: 60,
            origin: ConversationListOrigin.cron,
            parent: familyParentId,
            archived: true,
          ),
          familyItem(5, 'Plain chat', minutesAgo: 10),
        ],
        desktop: true,
        filter: const SidebarArchived(),
      );
      expect(find.text(familyParentTitle), findsNWidgets(2));
      expect(find.byType(ConversationThreadMarker), findsOneWidget);
      expect(find.byType(ConversationThreadLeading), findsNothing);
      expect(find.byType(ConversationEarlierThreadsRow), findsNothing);
    },
  );

  _testWidgets('a thread whose parent is not listed is flat with the marker', (
    tester,
  ) async {
    await _mount(
      tester,
      () => [
        for (final item in familyFixture(threads: 3, orphan: true))
          if (item.parentConversationId != null) item,
      ],
    );
    expect(find.text(familyParentTitle), findsNWidgets(3));
    expect(find.byType(ConversationThreadMarker), findsNWidgets(3));
    expect(find.byType(ConversationThreadLeading), findsNothing);
  });

  _testWidgets('the thread glyph is mirrored in right-to-left text', (
    tester,
  ) async {
    await _mount(
      tester,
      () => familyFixture(threads: 1),
      locale: const Locale('ar'),
    );
    final glyph = find.byType(ConversationThreadGlyph).first;
    final flip = tester.widget<Transform>(
      find.descendant(of: glyph, matching: find.byType(Transform)),
    );
    expect(flip.transform.storage[0], -1);
  });
}
