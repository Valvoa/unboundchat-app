// SPDX-License-Identifier: MIT
// Multi-locale smoke: pump each top-level screen in German and
// Japanese, asserting no exceptions and no leaked localization markers.
//
// Two locales (not 31) — German exposes long-string overflow paths and
// Japanese exposes font-fallback issues. Static l10n completeness is
// already covered by tool/verify_l10n.dart across all 31 locales.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/assistant_hub/presentation/screens/assistant_hub_screen.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/onboarding/presentation/screens/onboarding_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/projects_screen.dart';
import 'package:unboundchat/features/self_hosted/presentation/screens/self_hosted_endpoints_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/settings_screen.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';

import '../_harness/scenario_harness.dart';

typedef _ScreenBuilder = Widget Function();

void main() {
  group('Multi-locale rendering smoke (de, ja)', () {
    setUp(() async {
      await initTestPreferences();
    });

    final screens = <String, _ScreenBuilder>{
      'OnboardingScreen': () => OnboardingScreen(onComplete: () {}),
      'ChatScreen': () => const ChatScreen(),
      'ConversationsListScreen': () => const ConversationsListScreen(),
      'SearchScreen': () => const SearchScreen(),
      'ProjectsScreen': () => const ProjectsScreen(),
      'ModelSelectionScreen': () => const ModelSelectionScreen(),
      'SettingsScreen': () => const SettingsScreen(),
      'AssistantHubScreen': () => const AssistantHubScreen(),
      'SubscriptionScreen': () => const SubscriptionScreen(),
      'SelfHostedEndpointsScreen': () => const SelfHostedEndpointsScreen(),
    };

    for (final locale in const [Locale('de'), Locale('ja')]) {
      for (final entry in screens.entries) {
        testWidgets('${entry.key} renders cleanly in ${locale.languageCode}', (
          tester,
        ) async {
          final (overrides: overrides, db: _) = createTestOverrides();
          final List<Override> all = [...overrides, ...streamOverrides()];
          await renderAndAssertHealthy(
            tester,
            child: entry.value(),
            overrides: all,
            locale: locale,
            screenName: '${entry.key} (${locale.languageCode})',
          );
        });
      }
    }
  });
}
