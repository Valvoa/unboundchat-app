// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/markdown_details.dart';
import 'package:unboundchat/core/utils/markdown_complexity_analyzer.dart';
import 'package:unboundchat/core/utils/markdown_normalizer.dart';

void main() {
  MarkdownDetailsSegment block(String source) =>
      splitMarkdownDetails(source).whereType<MarkdownDetailsSegment>().single;

  test(
    'same-line endings preserve following prose and sibling disclosures',
    () {
      final parts = splitMarkdownDetails(
        '<details><summary>More</summary>body</details>\nafter'
        '<details><summary>Next</summary>two</details>tail',
      );
      expect(parts, hasLength(4));
      final first = parts[0] as MarkdownDetailsSegment;
      expect(first.summary, 'More');
      expect(first.body, 'body');
      expect(first.isClosed, isTrue);
      expect(first.initiallyOpen, isFalse);
      expect((parts[1] as MarkdownTextSegment).text, '\nafter');
      expect((parts[2] as MarkdownDetailsSegment).body, 'two');
      expect((parts[2] as MarkdownDetailsSegment).isClosed, isTrue);
      expect((parts[3] as MarkdownTextSegment).text, 'tail');
    },
  );

  test('same-line nested tags and masked code retain source boundaries', () {
    final outer = block(
      '<details>outer `<details>` <details>child</details>'
      ' `</details>` end</details>',
    );
    expect(outer.isClosed, isTrue);
    expect(
      outer.body,
      'outer `<details>` <details>child</details> `</details>` end',
    );
    final inner = splitMarkdownDetails(outer.body, depth: 1);
    expect((inner[1] as MarkdownDetailsSegment).body, 'child');
    expect((inner[2] as MarkdownTextSegment).text, ' `</details>` end');
    final live = block('<details>one<details>two</details>streaming');
    expect(live.isClosed, isFalse);
    expect(live.body, 'one<details>two</details>streaming');
    expect(live.initiallyOpen, isTrue);
  });

  test('basic block and sibling ordering', () {
    final parts = splitMarkdownDetails(
      'before\n<details>\n<summary>One</summary>\n**body**\n</details>\nbetween\n'
      '<details>\n<summary>Two</summary>\nsecond\n</details>\nafter',
    );
    expect(parts, hasLength(5));
    expect((parts[0] as MarkdownTextSegment).text, 'before\n');
    expect((parts[1] as MarkdownDetailsSegment).summary, 'One');
    expect((parts[1] as MarkdownDetailsSegment).body, '**body**');
    expect((parts[1] as MarkdownDetailsSegment).initiallyOpen, isFalse);
    expect((parts[3] as MarkdownDetailsSegment).summary, 'Two');
    expect((parts[4] as MarkdownTextSegment).text, '\nafter');
  });

  test('case insensitive open attribute, not an attribute value', () {
    expect(block('<DETAILS OPEN>\nbody\n</DETAILS>').initiallyOpen, isTrue);
    expect(
      block('<details title="open">\nbody\n</details>').initiallyOpen,
      isFalse,
    );
  });

  test('same-line inline summary strips HTML but preserves code', () {
    final detail = block(
      '<details><summary><b>**More**</b> `<i>` [link](url)</summary>\nbody\n</details>',
    );
    expect(detail.summary, '**More** `<i>` [link](url)');
    expect(detail.body, 'body');
  });

  test('missing and empty summaries leave localized fallback to caller', () {
    expect(block('<details>\nbody\n</details>').summary, isEmpty);
    expect(
      block('<details><summary> </summary>\nbody\n</details>').summary,
      isEmpty,
    );
    expect(block('<details>\nbody\n</details>').body, 'body');
  });

  test('nested levels two and four retain the matching closing boundary', () {
    var source = 'leaf';
    for (var i = 4; i >= 1; i--) {
      source = '<details><summary>Level $i</summary>\n$source\n</details>';
    }
    for (var depth = 0; depth < 3; depth++) {
      final detail =
          splitMarkdownDetails(source, depth: depth).single
              as MarkdownDetailsSegment;
      expect(detail.summary, 'Level ${depth + 1}');
      expect(detail.isClosed, isTrue);
      source = detail.body;
    }
    final literal =
        splitMarkdownDetails(source, depth: 3).single as MarkdownTextSegment;
    expect(
      literal.text,
      '<details><summary>Level 4</summary>\nleaf\n</details>',
    );
  });

  test('fences and inline code never split or lose orphan tags', () {
    for (final fence in ['```', '~~~', '````']) {
      final source =
          '$fence\n<details>\n<summary>Code</summary>\n</details>\n$fence';
      expect(
        (splitMarkdownDetails(source).single as MarkdownTextSegment).text,
        source,
      );
    }
    const prefixed = '`prefix` <details>\nbody';
    expect(
      (splitMarkdownDetails(prefixed).first as MarkdownTextSegment).text,
      '`prefix` ',
    );
    expect(
      (splitMarkdownDetails(prefixed).last as MarkdownDetailsSegment).body,
      'body',
    );
    const inline = '`<details>` and `</details>` and `<summary>`';
    expect(
      (splitMarkdownDetails(inline).single as MarkdownTextSegment).text,
      inline,
    );
  });

  test('code before a summary is body content, never discarded', () {
    final detail = block(
      '<details>\n`prefix` <summary>Body text</summary>\n</details>',
    );
    expect(detail.summary, isEmpty);
    expect(detail.body, '`prefix` <summary>Body text</summary>');
  });

  test('unclosed block is open and contains the rest', () {
    final detail = block('<details><summary>Live</summary>\nrest\nlast');
    expect(detail.initiallyOpen, isTrue);
    expect(detail.isClosed, isFalse);
    expect(detail.body, 'rest\nlast');
  });

  test('orphan closing and summary tags are removed', () {
    final parts = splitMarkdownDetails(
      'before\n</details>\n<summary>orphan</summary>',
    );
    expect((parts.single as MarkdownTextSegment).text, 'before\n\norphan');
  });

  test('normalizer preserves details and analyzer routes them', () {
    const source = '<details><summary>More</summary>\nbody\n</details>';
    expect(normalizeMarkdownForRendering(source), source);
    expect(
      MarkdownComplexityAnalyzer.analyze(source),
      MarkdownComplexity.segmented,
    );
    expect(
      MarkdownComplexityAnalyzer.analyze('`<details>`'),
      MarkdownComplexity.simple,
    );
  });

  test('copy contains summary and body without disclosure tags', () {
    final copy = markdownDetailsCopyText(
      '<details><summary>**More**</summary>\nbody\n</details>',
      defaultSummary: 'Details',
    );
    expect(copy, contains('**More**\n'));
    expect(copy, contains('body'));
    expect(copy, isNot(contains('<')));
    expect(
      markdownDetailsCopyText(
        '<details>\nbody\n</details>',
        defaultSummary: 'Details',
      ),
      'Details\nbody',
    );
    expect(
      markdownDetailsCopyText(
        '<details><summary>A `code` label</summary>\nbody\n</details>',
        defaultSummary: 'Details',
      ),
      'A `code` label\nbody',
    );
    expect(
      markdownDetailsCopyText('`<details>`', defaultSummary: 'Details'),
      '`<details>`',
    );
  });

  test('5000 lines and 1000 blocks complete within one second', () {
    final source = List.generate(
      1000,
      (i) => '<details>\n<summary>$i</summary>\nbody\n</details>\ntext',
    ).join('\n');
    final timer = Stopwatch()..start();
    final parts = splitMarkdownDetails(source);
    timer.stop();
    expect(parts.whereType<MarkdownDetailsSegment>(), hasLength(1000));
    expect(timer.elapsed, lessThan(const Duration(seconds: 1)));
  });
}
