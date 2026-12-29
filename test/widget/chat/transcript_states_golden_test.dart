// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/citation_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_code_highlight.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/streaming_indicator.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

const _pagerCode = 'items.addAll(page.items);\nif (cursor == null) break;\n';

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    await CodeHighlightCache.shared.highlight(_pagerCode, 'dart');
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      for (final direction in TextDirection.values) {
        testWidgets(
          '${brightness.name} ${formFactor.name} ${direction.name} transcript states',
          (tester) async {
            prepareDesignGoldenViewport(tester, formFactor);
            final size = formFactor.isDesktop
                ? const Size(1280, 1500)
                : const Size(412, 1500);
            tester.view.physicalSize = size * 2;
            await initTestPreferences();
            final (:overrides, :db) = createTestOverrides();
            addTearDown(db.close);

            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: formFactor,
              overrides: [
                ...overrides,
                ...streamOverrides(settled: true),
                for (final id in [901, 902, 903])
                  messageAttachmentsProvider(
                    id,
                  ).overrideWithValue(const AsyncData(<Attachment>[])),
                messageCitationsProvider(902).overrideWithValue(
                  AsyncData([
                    buildTestCitation(
                      id: 10,
                      messageId: 902,
                      citationIndex: 1,
                      title: 'Source for the answer',
                    ),
                  ]),
                ),
                thinkingDurationCacheProvider.overrideWithBuild(
                  (ref, notifier) => {902: const Duration(seconds: 6)},
                ),
              ],
              home: Directionality(
                textDirection: direction,
                child: AppCanvas(
                  child: Scaffold(
                    body: SingleChildScrollView(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          const Text(
                            'TODAY',
                            textAlign: TextAlign.center,
                            style: AppTypography.sectionHeader,
                          ),
                          MessageBubble(
                            message: buildTestMessage(
                              id: 901,
                              content:
                                  'Why does the sync pager skip the last page?',
                            ),
                          ),
                          MessageBubble(
                            message: buildTestMessage(
                              id: 902,
                              role: MessageRole.assistant,
                              modelId: 'anthropic/claude-opus-5',
                              thinkingContent:
                                  'Read the cursor, then append the page.',
                              content:
                                  'The loop exits before the last page is added. '
                                  'Move `items.addAll` above the check.\n\n'
                                  '```dart\n$_pagerCode```',
                            ),
                          ),
                          const CitationSection(
                            messageId: 902,
                            webSearchUsed: true,
                          ),
                          MessageBubble(
                            message: buildTestMessage(
                              id: 903,
                              content: 'Actually, only clauses 4 to 9.',
                              status: MessageStatus.cancelled,
                            ),
                          ),
                          const StreamingIndicator(
                            streamingContent:
                                'Sure. Here is a first pass you can use.',
                            streamingThinkingContent: '',
                            streamingModelId: 'deepseek/deepseek-r3',
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );

            expect(
              tester
                  .widget<SelectableText>(
                    find.byKey(const ValueKey('chat-code-body-dart')),
                  )
                  .textSpan,
              isNotNull,
              reason: 'Goldens capture the completed syntax parse',
            );
            await expectLater(
              find.byType(Scaffold),
              matchesGoldenFile(
                'goldens/transcript_states_${brightness.name}_${direction.name}_${formFactor.name}.png',
              ),
            );
          },
        );
      }
    }
  }
}
