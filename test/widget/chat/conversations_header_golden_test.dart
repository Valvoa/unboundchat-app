// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_unread_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void testHeaderWidgets(String description, WidgetTesterCallback callback) {
  testWidgets(description, (tester) async {
    try {
      await callback(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    }
  });
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  // The real header reads nudge and notification-content preferences. Keep
  // their empty-install state deterministic without a native plugin channel.
  setUp(() => SharedPreferences.setMockInitialValues({}));

  final now = DateTime(2026, 7, 14, 18);
  final cases = <_HeaderGoldenCase>[
    const _HeaderGoldenCase(
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      isPro: false,
    ),
    const _HeaderGoldenCase(
      brightness: Brightness.dark,
      formFactor: DesignGoldenFormFactor.mobile,
      isPro: true,
    ),
    const _HeaderGoldenCase(
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.desktop,
      isPro: true,
    ),
    const _HeaderGoldenCase(
      brightness: Brightness.dark,
      formFactor: DesignGoldenFormFactor.desktop,
      isPro: false,
    ),
  ];

  for (final goldenCase in cases) {
    testHeaderWidgets(
      '${goldenCase.name} conversations header under realistic load',
      (tester) async {
        prepareDesignGoldenViewport(tester, goldenCase.formFactor);
        final (:overrides, :db) = createTestOverrides(
          effectivePro: goldenCase.isPro,
        );
        addTearDown(db.close);
        final conversations = _representativeConversations();

        await pumpDesignGolden(
          tester,
          brightness: goldenCase.brightness,
          formFactor: goldenCase.formFactor,
          overrides: [
            ...overrides,
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(const ChatEngineCatalog(agents: [])),
            ),
            chatNowProvider.overrideWithValue(now),
            // Every fixture chat has an unread reply.
            for (final override in streamOverrides(
              conversations: conversations,
              conversationsWithoutFolder: conversations,
              bookmarkedConversations: conversations
                  .where((conversation) => conversation.isBookmarked)
                  .toList(),
              settled: true,
            ))
              if (override.origin != unseenLocalConversationIdsProvider)
                override,
            unseenLocalConversationIdsProvider.overrideWithValue(
              AsyncData({
                for (final conversation in conversations) conversation.id,
              }),
            ),
          ],
          home: Scaffold(
            body: Center(
              child: RepaintBoundary(
                key: const Key('conversations-loaded-preview'),
                child: SizedBox(
                  width: goldenCase.formFactor.isDesktop ? 440 : null,
                  child: const ConversationsListScreen(),
                ),
              ),
            ),
          ),
        );

        await expectLater(
          find.byKey(const Key('conversations-loaded-preview')),
          matchesGoldenFile(
            'goldens/conversations_header_${goldenCase.name}.png',
          ),
        );
      },
    );
  }
}

List<Conversation> _representativeConversations() {
  const titles = <String>[
    'Quarterly product strategy and launch readiness review',
    'Summarize the customer research interviews from this week',
    'Flutter desktop accessibility audit follow-up',
    'Compare privacy policies for the shortlisted AI providers',
    'Draft a careful response to the enterprise security questionnaire',
    'Ideas for a calm onboarding experience with clear boundaries',
    'Investigate intermittent Windows installer signing failures',
    'Plan the July release without disrupting existing conversations',
    'Translate the new account recovery flow into supported languages',
    'Analyze API latency across the last thirty production sessions',
    'Prepare meeting notes for the design system implementation review',
    'Research local-first sync conflict resolution approaches',
    'Refine the agent permission copy for destructive shell commands',
    'Create a migration checklist for encrypted conversation exports',
    'Explain the model routing fallback in plain language',
    'Review the mobile navigation regressions reported by beta users',
    'Write test cases for long titles and unusually large text settings',
    'Organize provider credentials without exposing sensitive values',
    'Explore a new icon treatment for bookmarked conversations',
    'Document the release archive and symbol upload procedure',
    'Triage feedback from the latest store-testable Android build',
    'Outline an offline recovery strategy for unfinished agent runs',
    'Check whether search results preserve folder and project context',
    'Build a concise post-mortem for the failed research run',
    'Prepare a usability study for right-to-left conversation lists',
    'Audit touch targets throughout the compact desktop workspace',
    'Capture open questions before the next architecture review',
  ];
  return [
    for (var index = 0; index < titles.length; index++)
      buildTestConversation(
        id: index + 1,
        title: titles[index],
        emoji: switch (index % 5) {
          0 => '🚀',
          1 => '📚',
          2 => '🔒',
          _ => null,
        },
        isBookmarked: index == 2 || index == 9 || index == 18,
        updatedAt: DateTime(2026, 7, 14).subtract(Duration(hours: index)),
      ),
  ];
}

class _HeaderGoldenCase {
  const _HeaderGoldenCase({
    required this.brightness,
    required this.formFactor,
    required this.isPro,
  });

  final Brightness brightness;
  final DesignGoldenFormFactor formFactor;
  final bool isPro;

  String get name =>
      '${brightness.name}_${formFactor.name}_${isPro ? 'pro' : 'free'}';
}
