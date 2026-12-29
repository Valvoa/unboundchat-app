// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_family_rows.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/test_provider_overrides.dart';
import 'conversation_families_fixtures.dart';

enum _Scene { one, collapsed, expanded, orphan }

List<ConversationListItem> _rows(_Scene scene, {bool unread = false}) =>
    switch (scene) {
      _Scene.one => familyFixture(threads: 1),
      _Scene.collapsed ||
      _Scene.expanded => familyFixture(unreadThread: unread),
      _Scene.orphan => familyFixture(threads: 3, orphan: true),
    };

Widget _home(bool desktop) => !desktop
    ? const ConversationsListScreen()
    : Builder(
        builder: (context) => Scaffold(
          backgroundColor: context.chroma.canvas,
          body: Align(
            alignment: AlignmentDirectional.centerStart,
            child: SizedBox(
              width: 280,
              child: ChatSidebar(
                selectedConversationId: null,
                filter: const SidebarAllChats(),
                onSelectConversation: (_) {},
                onNewChat: () {},
                onOpenSearch: () {},
                onOpenSettings: () {},
                onOpenSyncSettings: () {},
                onFilterChanged: (_) {},
              ),
            ),
          ),
        ),
      );

List<Override> _overrides(List<ConversationListItem> rows) {
  final (:overrides, :db) = createTestOverrides();
  addTearDown(db.close);
  return [
    ...overrides,
    cachedAgentProfilesProvider.overrideWithValue(const {}),
    ...streamOverrides(
      conversations: const [],
      conversationsWithoutFolder: const [],
      settled: true,
      visibleItems: () => rows,
    ),
    chatNowProvider.overrideWithValue(familiesNow),
    chatEngineCatalogProvider.overrideWith(
      (_) => Stream.value(const ChatEngineCatalog(agents: [])),
    ),
  ];
}

Future<void> _settle(WidgetTester tester, _Scene scene) async {
  await tester.pumpAndSettle();
  if (scene == _Scene.expanded) {
    await tester.tap(find.byType(ConversationEarlierThreadsRow));
    await tester.pumpAndSettle();
    expect(find.text('Hide earlier threads'), findsOneWidget);
  }
}

Future<void> _finish(WidgetTester tester, String name) async {
  await expectLater(
    find.byType(MaterialApp),
    matchesGoldenFile('goldens/$name.png'),
  );
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final brightness in Brightness.values) {
    for (final device in DesignGoldenFormFactor.values) {
      for (final scene in _Scene.values) {
        final name =
            'agent_threads_${scene.name}_${brightness.name}_${device.name}';
        testWidgets(name, (tester) async {
          prepareDesignGoldenViewport(tester, device);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: device,
            tickerModeEnabled: true,
            overrides: _overrides(_rows(scene)),
            home: _home(device.isDesktop),
          );
          await _settle(tester, scene);
          await _finish(tester, name);
        });
      }
    }
  }

  testWidgets('agent_threads_collapsed_light_mobile_text2', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      tickerModeEnabled: true,
      textScale: 2,
      overrides: _overrides(_rows(_Scene.collapsed)),
      home: _home(false),
    );
    await _settle(tester, _Scene.collapsed);
    await _finish(tester, 'agent_threads_collapsed_light_mobile_text2');
  });

  testWidgets('agent_threads_collapsed_light_phone_rtl', (tester) async {
    await pumpOpenRailGolden(
      tester,
      home: _home(false),
      brightness: Brightness.light,
      locale: const Locale('ar'),
      textDirection: TextDirection.rtl,
      overrides: _overrides(_rows(_Scene.collapsed, unread: true)),
    );
    await _settle(tester, _Scene.collapsed);
    await _finish(tester, 'agent_threads_collapsed_light_phone_rtl');
  });

  for (final (index, brightness) in [
    (5, Brightness.light),
    (6, Brightness.dark),
  ]) {
    final name = 'agent_threads_unread_accent${index}_${brightness.name}_phone';
    testWidgets(name, (tester) async {
      await pumpOpenRailGolden(
        tester,
        home: _home(false),
        brightness: brightness,
        accent: AccentPresets.all[index].color,
        overrides: _overrides(_rows(_Scene.collapsed, unread: true)),
      );
      await _settle(tester, _Scene.collapsed);
      await _finish(tester, name);
    });
  }
}
