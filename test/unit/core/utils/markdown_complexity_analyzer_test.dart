// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/markdown_complexity_analyzer.dart';
import 'package:unboundchat/core/utils/markdown_normalizer.dart';

void main() {
  test('shared tilde fence grammar routes code but not strikethrough', () {
    for (final source in [
      '~~~text\nhello\n~~~',
      '   ~~~~dart\n**literal**\n~~~~',
      '~~~text\nstreaming',
    ]) {
      expect(
        MarkdownComplexityAnalyzer.analyze(source),
        MarkdownComplexity.complex,
      );
      expect(
        MarkdownComplexityAnalyzer.analyze(
          normalizeMarkdownForRendering(source),
        ),
        MarkdownComplexity.complex,
      );
    }
    for (final source in ['~~deleted~~', 'ordinary ~~~ inline', '`~~~`']) {
      expect(
        MarkdownComplexityAnalyzer.analyze(source),
        MarkdownComplexity.simple,
      );
    }
  });

  test(
    'display math uses the full renderer before and after normalization',
    () {
      for (final source in [
        r'$$x$$',
        'Before.\n\$\$\nx^2 + y^2 = z^2\n\$\$\nAfter.',
        r'Before. \[x^2\] After.',
        '\\[\nx^2\n\\]',
      ]) {
        expect(
          MarkdownComplexityAnalyzer.analyze(source),
          MarkdownComplexity.complex,
        );
        expect(
          MarkdownComplexityAnalyzer.analyze(
            normalizeMarkdownForRendering(source),
          ),
          MarkdownComplexity.complex,
        );
      }
    },
  );

  test('routes colon-aligned tables to the full renderer', () {
    expect(
      MarkdownComplexityAnalyzer.analyze('| A | B |\n|:-:|:--|\n| 1 | 2 |'),
      MarkdownComplexity.complex,
    );
    expect(
      MarkdownComplexityAnalyzer.analyze('A | B\n:-: | :--\n1 | 2'),
      MarkdownComplexity.complex,
    );
  });

  test('routes top-level plus bullets to the full renderer', () {
    expect(
      MarkdownComplexityAnalyzer.analyze('+ First\n+ Second'),
      MarkdownComplexity.complex,
    );
  });

  test('routes supported inline HTML to the full renderer', () {
    for (final tag in ['u', 'sub', 'sup', 'mark']) {
      expect(
        MarkdownComplexityAnalyzer.analyze('A <$tag>word</$tag>.'),
        MarkdownComplexity.complex,
        reason: tag,
      );
    }
  });
}
