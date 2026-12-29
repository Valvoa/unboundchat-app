// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/citation_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_user_footer.dart';
import 'package:unboundchat/features/chat/presentation/widgets/url_preview_card.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

// Chat surfaces whose copy used to be hardcoded English. Each case renders a
// locale whose translation differs from English.

const _de = Locale('de');

Finder _interactiveLabelled(String label) =>
    find.byWidgetPredicate((w) => w is Interactive && w.semanticLabel == label);

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets('chat header icon buttons have localized labels', (tester) async {
    final (overrides: overrides, db: _) = createTestOverrides();
    final l10n = lookupAppLocalizations(_de);

    await tester.pumpWidget(
      createTestApp(
        locale: _de,
        overrides: [...overrides, ...streamOverrides()],
        child: Scaffold(
          body: ChatAppBar(
            onSearchPressed: () {},
            onMenuPressed: () {},
            conversationId: null,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(_interactiveLabelled(l10n.back), findsOneWidget);
    expect(_interactiveLabelled(l10n.search), findsOneWidget);
    expect(_interactiveLabelled(l10n.moreActions), findsOneWidget);
    expect(_interactiveLabelled('More'), findsNothing);
  });

  testWidgets('search empty state, filters and no-match copy are localized', (
    tester,
  ) async {
    final (overrides: overrides, db: db) = createTestOverrides();
    addTearDown(db.close);
    final l10n = lookupAppLocalizations(_de);

    await tester.pumpWidget(
      createTestApp(
        locale: _de,
        overrides: [...overrides, ...streamOverrides()],
        child: const SearchScreen(),
      ),
    );
    await tester.pump();

    expect(find.text(l10n.searchEmptyTitle), findsOneWidget);
    expect(find.text(l10n.searchEmptySubtitle), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'qqzz');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text(l10n.modelFilterAll), findsOneWidget);
    expect(find.text(l10n.messages), findsOneWidget);
    expect(find.text(l10n.conversations), findsOneWidget);
    expect(find.text(l10n.searchNoMatchesFor('qqzz')), findsOneWidget);
  });

  testWidgets('search result section and pinned badge are localized', (
    tester,
  ) async {
    final (overrides: overrides, db: db) = createTestOverrides();
    addTearDown(db.close);
    await insertTestConversation(
      db,
      title: 'Quarzit notes',
      isBookmarked: true,
    );
    final l10n = lookupAppLocalizations(_de);

    await tester.pumpWidget(
      createTestApp(
        locale: _de,
        overrides: [...overrides, ...streamOverrides()],
        child: const SearchScreen(),
      ),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField).first, 'Quarzit');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.text(l10n.conversations.toUpperCase()), findsOneWidget);
    expect(find.text(l10n.pinned), findsOneWidget);
    expect(find.text('CONVERSATIONS'), findsNothing);
  });

  testWidgets('citation controls and fallback chip label are localized', (
    tester,
  ) async {
    final (overrides: overrides, db: db) = createTestOverrides();
    addTearDown(db.close);
    // No host and no title: the chip falls back to the "Source" label.
    final citation = buildTestCitation(id: 9, messageId: 22, url: 'http://[');
    final l10n = lookupAppLocalizations(_de);

    await tester.pumpWidget(
      createTestApp(
        locale: _de,
        overrides: [
          ...overrides,
          ...streamOverrides(settled: true),
          messageCitationsProvider(22).overrideWithValue(AsyncData([citation])),
        ],
        child: const Scaffold(
          body: CitationSection(messageId: 22, webSearchUsed: true),
        ),
      ),
    );
    await tester.pump();

    expect(_interactiveLabelled(l10n.expandSources), findsOneWidget);
    expect(
      _interactiveLabelled(l10n.openSourceUrl(citation.url)),
      findsOneWidget,
    );
    expect(find.text(l10n.sourceLabel), findsOneWidget);
    await tester.tap(_interactiveLabelled(l10n.expandSources));
    await tester.pump();
    expect(_interactiveLabelled(l10n.collapseSources), findsOneWidget);
  });

  testWidgets('URL preview fallbacks are localized', (tester) async {
    final (overrides: overrides, db: _) = createTestOverrides();
    final l10n = lookupAppLocalizations(_de);

    await tester.pumpWidget(
      createTestApp(
        locale: _de,
        overrides: overrides,
        child: Scaffold(
          body: UrlPreviewCard(citation: buildTestCitation(url: 'http://[')),
        ),
      ),
    );
    await tester.pump();

    expect(find.text(l10n.unknown), findsOneWidget);
    expect(find.text(l10n.untitled), findsOneWidget);
  });

  testWidgets('offline sync tooltip is localized', (tester) async {
    // German keeps the English word, so use French here.
    const fr = Locale('fr');
    final l10n = lookupAppLocalizations(fr);

    await tester.pumpWidget(
      createTestApp(
        locale: fr,
        overrides: [
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.ready(),
          ),
          isSyncInProgressProvider.overrideWithValue(false),
          syncStatusProvider.overrideWithValue(
            AsyncData(SyncStatus(state: SyncState.offline)),
          ),
          currentUserProvider.overrideWithValue(null),
          pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
        ],
        child: ConversationsUserFooter(
          onSettings: () {},
          onSyncSettings: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.byTooltip(l10n.syncOffline), findsOneWidget);
    expect(find.byTooltip('Offline'), findsNothing);
  });
}
