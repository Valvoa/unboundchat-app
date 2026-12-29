// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_actions.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('${brightness.name} ${formFactor.name} tech info golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        final conversation = buildTestConversation(
          title: 'Technical sample',
          createdAt: DateTime(2026, 9, 28, 10),
          updatedAt: DateTime(2026, 9, 28, 11),
        );
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            conversationProvider(1).overrideWithValue(AsyncData(conversation)),
            conversationStatsProvider(1).overrideWithValue(
              AsyncData(
                ConversationStats(
                  messageCount: 12,
                  userMessages: 6,
                  assistantMessages: 6,
                  totalPromptTokens: 3100,
                  totalCompletionTokens: 1200,
                  totalCost: 0.27,
                  webSearchUsed: false,
                  searchCost: 0,
                ),
              ),
            ),
          ],
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showTechnicalInfo(context, conversation),
                child: const Opacity(opacity: 0, child: Text('open')),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/tech_info_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
