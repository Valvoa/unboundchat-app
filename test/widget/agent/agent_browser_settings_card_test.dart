// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_chat_settings_sheet.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_signed_in_sites_card.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/test_data_builders.dart';
import 'agent_browser_test_fakes.dart';
import 'settings/runtime_settings_test_support.dart';

void main() {
  setUp(() async => initTestPreferences());

  testWidgets(
    'signed-in sites are in global Agent settings, not chat settings',
    (tester) async {
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      final all = [
        ...overrides,
        ...FakeAgentBrowserControls().overrides,
        soulStore(FakeRuntimeSoulStore()),
      ];
      await tester.pumpWidget(
        createTestApp(
          overrides: all,
          child: const Scaffold(body: AgentChatSettingsSheet(asPane: true)),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.scrollUntilVisible(
        find.byType(RuntimeSignedInSitesCard),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.byType(RuntimeSignedInSitesCard), findsOneWidget);

      await tester.pumpWidget(
        createTestApp(
          overrides: all,
          child: Scaffold(
            body: AgentChatSettingsSheet(
              conversationId: conversation.id,
              asPane: true,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(RuntimeSignedInSitesCard), findsNothing);
    },
  );
}
