// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_agent_settings_screen.dart';
import 'package:unboundchat/features/agent/data/providers/runtime_chat_settings_load_provider.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_signed_in_sites_card.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_soul_editor_screen.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_chat_settings_sheet.dart';

import '../../../helpers/design_golden_harness.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_provider_overrides.dart';
import '../agent_browser_test_fakes.dart';
import 'runtime_settings_test_support.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('${brightness.name} ${formFactor.name} Settings → Agent', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await initTestPreferences();
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);

        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            ...overrides,
            ...FakeAgentBrowserControls(
              sites: const ['accounts.example.com', 'shop.example.org'],
            ).overrides,
            soulStore(FakeRuntimeSoulStore(text: 'You are Ada.')),
          ],
          home: const RuntimeAgentSettingsScreen(),
        );
        await tester.pump(const Duration(milliseconds: 50));

        final root = find.byType(RuntimeAgentSettingsScreen);
        await expectLater(
          root,
          matchesGoldenFile(
            'goldens/runtime_agent_settings_${brightness.name}_${formFactor.name}.png',
          ),
        );

        if (!formFactor.isDesktop) {
          // The lower half: memory switches and signed-in sites.
          await tester.scrollUntilVisible(
            find.byKey(RuntimeSignedInSitesCard.forgetAllKey),
            300,
            scrollable: find
                .descendant(
                  of: find.byType(RuntimeAgentSettingsBody),
                  matching: find.byType(Scrollable),
                )
                .first,
          );
          await tester.pump(const Duration(milliseconds: 50));
          await expectLater(
            root,
            matchesGoldenFile(
              'goldens/runtime_agent_settings_${brightness.name}_${formFactor.name}_lower.png',
            ),
          );
        }
      });

      testWidgets('${brightness.name} ${formFactor.name} identity editor', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await initTestPreferences();
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            ...overrides,
            soulStore(
              FakeRuntimeSoulStore(
                text:
                    '# Ada\n\nYou are calm and precise. Keep answers short, '
                    'explain trade-offs, and ask before anything you cannot '
                    'undo.\n',
              ),
            ),
          ],
          home: const RuntimeSoulEditorScreen(),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await expectLater(
          find.byType(RuntimeSoulEditorScreen),
          matchesGoldenFile(
            'goldens/runtime_soul_editor_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });

      testWidgets('${brightness.name} ${formFactor.name} chat settings', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await initTestPreferences();
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final conversation = await insertTestConversation(db);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            ...overrides,
            // The golden harness disables TickerMode, which pauses Riverpod
            // subscriptions. Pin known data; widget regressions exercise the
            // actual repository load, deadlines and Retry independently.
            runtimeChatSettingsLoadProvider(
              conversation.id,
            ).overrideWith((ref) => AgentChatSettingsOverride.empty),
          ],
          // The sheet paints on the sheet surface, as showAppSheet does.
          home: Builder(
            builder: (context) => Material(
              color: context.chroma.surface,
              child: SafeArea(
                child: AgentChatSettingsSheet(conversationId: conversation.id),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Private chat'), findsOneWidget);
        await expectLater(
          find.byType(AgentChatSettingsSheet),
          matchesGoldenFile(
            'goldens/runtime_chat_settings_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
