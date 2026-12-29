// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_details_section.dart';
import 'package:unboundchat/features/chat/presentation/widgets/lightweight_markdown.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final brightness in Brightness.values) {
    testWidgets('details collapsed and expanded ${brightness.name}', (
      tester,
    ) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        home: Scaffold(
          body: Center(
            child: RepaintBoundary(
              key: const ValueKey('details-golden'),
              child: Material(
                child: SizedBox(
                  width: 360,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      MarkdownDetailsSection(
                        summary: '**More** about this answer',
                        bodyBuilder: (_) => const Text('Hidden body'),
                      ),
                      const SizedBox(height: 16),
                      MarkdownDetailsSection(
                        summary: 'Sources and context',
                        initiallyOpen: true,
                        bodyBuilder: (_) => const LightweightMarkdown(
                          content:
                              'A **clear explanation** with inline `code`.',
                          selectionOwnedByAncestor: true,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await expectLater(
        find.byKey(const ValueKey('details-golden')),
        matchesGoldenFile('goldens/markdown_details_${brightness.name}.png'),
      );
    });
  }
}
