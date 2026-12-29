// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/agent_home_fixtures.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

/// The narrowest desktop sidebar (Windows).
const double _sidebarWidth = 280;

const _sidebarKey = ValueKey('sidebar');

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
    PaywallCopy.debugShowPaidFeatureRemindersOverride = true;
  });
  tearDown(() => PaywallCopy.debugShowPaidFeatureRemindersOverride = null);

  // Disposes the tree inside the test body, so the settled list's timers
  // are gone before the binding checks for pending ones.
  void testSidebar(String description, WidgetTesterCallback body) =>
      testWidgets(description, (tester) async {
        try {
          await body(tester);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        }
      });

  Future<void> pumpSidebar(
    WidgetTester tester, {
    required Locale locale,
    required bool pro,
  }) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.desktop);
    final (:db, :overrides) = createTestOverrides(effectivePro: pro);
    addTearDown(db.close);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.desktop,
      locale: locale,
      overrides: [
        ...overrides,
        ...streamOverrides(settled: true),
        currentUserProvider.overrideWithValue(null),
        cachedAgentProfilesProvider.overrideWithValue(const {}),
        chatEngineCatalogProvider.overrideWith(
          (_) => Stream.value(const ChatEngineCatalog(agents: fixtureAgents)),
        ),
      ],
      home: Scaffold(
        body: Align(
          alignment: AlignmentDirectional.topStart,
          child: RepaintBoundary(
            key: _sidebarKey,
            child: SizedBox(
              width: _sidebarWidth,
              height: 400,
              child: ChatSidebar(
                selectedConversationId: null,
                filter: const SidebarAllChats(),
                onSelectConversation: (_) {},
                onNewChat: () {},
                onOpenSearch: () {},
                onOpenSettings: () {},
                onOpenSyncSettings: () {},
                onFilterChanged: (_) {},
                onCollapse: () {},
              ),
            ),
          ),
        ),
      ),
    );
  }

  for (final pro in [false, true]) {
    for (final locale in AppLocalizations.supportedLocales) {
      testSidebar(
        'app name stays whole beside the ${pro ? 'Pro' : 'free'} pill '
        'at ${_sidebarWidth.toInt()} px in $locale',
        (tester) async {
          await pumpSidebar(tester, locale: locale, pro: pro);
          final l10n = lookupAppLocalizations(locale);

          expect(tester.takeException(), isNull);
          final title = find.text(l10n.appTitle);
          expect(
            tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
            isFalse,
            reason: 'the app name is cut off',
          );
          // The pill word is short enough to fit at full size.
          final word = find.text(pro ? l10n.tierPillPro : l10n.tierPillFree);
          expect(word, findsOneWidget);
          expect(
            tester.getRect(word).width,
            closeTo(
              tester.renderObject<RenderParagraph>(word).size.width,
              0.01,
            ),
            reason: 'the pill word only fits when scaled down',
          );
        },
      );
    }
  }

  for (final locale in [const Locale('ru'), const Locale('de')]) {
    testSidebar('free sidebar at ${_sidebarWidth.toInt()} px in $locale', (
      tester,
    ) async {
      await pumpSidebar(tester, locale: locale, pro: false);

      await expectLater(
        find.byKey(_sidebarKey),
        matchesGoldenFile(
          'goldens/sidebar_tier_pill/'
          'sidebar_free_${_sidebarWidth.toInt()}_${locale.languageCode}.png',
        ),
      );
    });
  }
}
