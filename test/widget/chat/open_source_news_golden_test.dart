// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/shared/widgets/open_source_news_card.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

const _titles = [
  'Weekend trip to Trieste',
  'Compare two phone contracts',
  'Bread recipe with less salt',
  'Questions for the landlord',
  'Spanish verbs, past tense',
  'Notes from the garden plan',
  'Letter to the insurance company',
  'Birthday ideas for Lena',
];

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final device in DesignGoldenFormFactor.values) {
      _golden(brightness, device);
    }
  }
  _golden(Brightness.light, DesignGoldenFormFactor.mobile, narrow: true);
}

void _golden(
  Brightness brightness,
  DesignGoldenFormFactor device, {
  bool narrow = false,
}) {
  final name =
      'open_source_news_${brightness.name}_${device.name}'
      '${narrow ? '_320_large_text' : ''}';
  testWidgets(name, (tester) async {
    await initTestPreferences(values: {'onboarding_completed': true});
    prepareDesignGoldenViewport(tester, device);
    if (narrow) tester.view.physicalSize = const Size(320, 740) * 2;
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final now = DateTime(2026, 7, 14, 18);
    final chats = [
      for (var i = 0; i < 24; i++)
        buildTestConversation(
          id: i + 1,
          title: _titles[i % _titles.length],
          updatedAt: now.subtract(Duration(minutes: 7 + i * 95)),
        ),
    ];
    await pumpDesignGolden(
      tester,
      brightness: brightness,
      formFactor: device,
      textScale: narrow ? 2 : 1,
      tickerModeEnabled: true,
      overrides: [
        ...overrides,
        ...streamOverrides(
          conversations: chats,
          conversationsWithoutFolder: chats,
          settled: true,
        ),
        chatNowProvider.overrideWithValue(now),
      ],
      home: !device.isDesktop
          ? const ConversationsListScreen()
          : Builder(
              builder: (context) => Scaffold(
                backgroundColor: context.chroma.canvas,
                body: Row(
                  children: [
                    SizedBox(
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
                    const Expanded(child: SizedBox()),
                  ],
                ),
              ),
            ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(OpenSourceNewsCard), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/$name.png'),
    );
    // The database streams close one timer tick after the app is gone.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}
