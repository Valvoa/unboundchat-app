// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_assistant_hub.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_keys.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_memory_tab.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_skill_detail.dart';
import 'package:unboundchat/features/chat/domain/ai_safety_policy.dart';
import 'package:unboundchat/features/chat/presentation/providers/ai_safety_policy_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';

import '../../../helpers/design_golden_harness.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/test_provider_overrides.dart';
import 'runtime_hub_test_support.dart';

/// Every hub tab, plus a skill's detail page, in light and dark on a phone
/// and inside the desktop settings shell.
void main() {
  setUpAll(loadDesignGoldenFonts);

  final pages = <String, Widget Function()>{
    'identity': () =>
        const RuntimeAssistantHubScreen(initialTab: RuntimeHubTab.identity),
    'safety_instruction': () =>
        const RuntimeAssistantHubScreen(initialTab: RuntimeHubTab.identity),
    'skills': () =>
        const RuntimeAssistantHubScreen(initialTab: RuntimeHubTab.skills),
    'memory': () =>
        const RuntimeAssistantHubScreen(initialTab: RuntimeHubTab.memory),
    'memory_archive': () =>
        const RuntimeAssistantHubScreen(initialTab: RuntimeHubTab.memory),
    'memory_archive_delete': () =>
        const RuntimeAssistantHubScreen(initialTab: RuntimeHubTab.memory),
    'skill_detail': () =>
        const RuntimeHubSkillDetailScreen(name: 'deep-research'),
  };

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      for (final page in pages.entries) {
        final suffix = '${page.key}_${brightness.name}_${formFactor.name}';
        testWidgets('runtime hub $suffix golden', (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final (:overrides, :db) = createTestOverrides(effectivePro: true);
          addTearDown(db.close);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            // Riverpod pauses listeners under a disabled TickerMode, so the
            // stream fixtures need it on; the harness keeps motion reduced.
            tickerModeEnabled: true,
            overrides: [
              ...runtimeHubFixtureOverrides(overrides),
              // The store build discloses the safety instruction; the picture
              // must not depend on which build flavour ran the test.
              includeAiSafetyPolicyProvider.overrideWithValue(true),
            ],
            home: formFactor.isDesktop
                ? DesktopSettingsShell(
                    initialCategory: SettingsCategory.chat,
                    initialPaneBuilder: (_) => page.value(),
                  )
                : page.value(),
          );
          for (var i = 0; i < 4; i++) {
            await tester.pump(const Duration(milliseconds: 1));
          }
          if (page.key.startsWith('memory_archive')) {
            await tester.scrollUntilVisible(
              find.byKey(const ValueKey(RuntimeHubKeys.archive)),
              400,
              scrollable: find
                  .descendant(
                    of: find.byType(RuntimeHubMemoryTab),
                    matching: find.byType(Scrollable),
                  )
                  .first,
            );
            await tester.pump(const Duration(milliseconds: 1));
          }
          if (page.key == 'memory_archive_delete') {
            // The confirmation "Delete old memories" opens.
            await tester.tap(
              find.byKey(const ValueKey(RuntimeHubKeys.archiveMenu)),
            );
            for (var i = 0; i < 4; i++) {
              await tester.pump(const Duration(milliseconds: 100));
            }
            await tester.tap(find.text('Delete old memories'));
            for (var i = 0; i < 4; i++) {
              await tester.pump(const Duration(milliseconds: 100));
            }
            expect(find.text('Delete old memories?'), findsOneWidget);
          }
          if (page.key == 'safety_instruction') {
            await tester.tap(
              find.byKey(const ValueKey(RuntimeHubKeys.safetyInstruction)),
            );
            for (var i = 0; i < 4; i++) {
              await tester.pump(const Duration(milliseconds: 100));
            }
            expect(find.text(aiSafetySystemPrompt.trim()), findsOneWidget);
          }
          // A dialog sits in the app's overlay, above the settings shell.
          final dialogOpen =
              page.key == 'memory_archive_delete' ||
              page.key == 'safety_instruction';
          final root = formFactor.isDesktop && !dialogOpen
              ? find.byType(DesktopSettingsShell)
              : find.byType(MaterialApp);
          if (page.key != 'skill_detail') {
            expect(
              find.byKey(const ValueKey(RuntimeHubKeys.panel)),
              findsOneWidget,
            );
          }
          await expectLater(
            root,
            matchesGoldenFile('goldens/runtime_hub_$suffix.png'),
          );
        });
      }
    }
  }
}
