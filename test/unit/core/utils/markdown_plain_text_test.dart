// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/markdown_plain_text.dart';

void main() {
  group('markdownToPlainText', () {
    test(
      'preview reads immutable task-checkbox children without changing them',
      () {
        expect(
          markdownToPlainText('- [x] Done\n- [ ] Next', omitUiFences: true),
          '• ☑ Done\n• ☐ Next',
        );
      },
    );

    test('preview omits complete, unfinished and nested visual fences', () {
      for (final fence in [
        '```ui\n{}\n```',
        '~~~ui\n{}',
        '> ```ui\n> {}\n> ```',
      ]) {
        expect(
          markdownToPlainText('**Before**\n\n$fence', omitUiFences: true),
          'Before',
        );
      }
    });

    test('removes emphasis, strikethrough, inline code, and heading marks', () {
      expect(
        markdownToPlainText('# **Strong** _soft_ ~~gone~~ `code`'),
        'Strong soft gone code',
      );
    });

    test('keeps paragraphs apart and drops rules', () {
      expect(markdownToPlainText('One\n\n---\n\nTwo'), 'One\n\nTwo');
    });

    test('renders nested lists, numbering, and task boxes', () {
      expect(
        markdownToPlainText(
          '- parent\n  3. third\n  4. fourth\n- [ ] pending\n- [x] done',
        ),
        '• parent\n  3. third\n  4. fourth\n• ☐ pending\n• ☑ done',
      );
    });

    test('keeps code contents and indentation without its fence', () {
      expect(
        markdownToPlainText(
          'Before\n\n```dart\n    **x**\nprint(1);\n```\n\nAfter',
        ),
        'Before\n\n    **x**\nprint(1);\n\nAfter',
      );
    });

    test('keeps angle brackets inside inline code', () {
      expect(
        markdownToPlainText('Use `List<String>` here'),
        'Use List<String> here',
      );
    });

    test('keeps angle brackets in plain coding text', () {
      const source = 'Use Vec<u8> and if a<b and c>d then';
      expect(markdownToPlainText(source), source);
    });

    test('strips an HTML image with a quoted data URL', () {
      expect(
        markdownToPlainText('<img src="data:image/png;base64,AAA"> after'),
        'after',
      );
    });

    test('strips supported HTML tags and a boolean open attribute', () {
      expect(
        markdownToPlainText(
          '<details open><summary>S</summary>\n\nBody\n\n</details>',
        ),
        'S\n\nBody',
      );
    });

    test('requires quotes on HTML attribute values', () {
      expect(markdownToPlainText('<span title="hint">ok</span>'), 'ok');
      expect(markdownToPlainText('<span title=hint>ok'), '<span title=hint>ok');
    });

    test('indents a second paragraph in a loose list item', () {
      expect(
        markdownToPlainText('- one\n\n- two\n\n  second para'),
        '• one\n• two\n  second para',
      );
    });

    test('collapses spaces around a removed image but keeps code spacing', () {
      expect(
        markdownToPlainText('Look ![x](data:image/png;base64,AAA) done'),
        'Look done',
      );
      expect(
        markdownToPlainText('Look <img src="data:image/png;base64,AAA"> done'),
        'Look done',
      );
      expect(markdownToPlainText('Keep `a  b` and a  b'), 'Keep a  b and a b');
    });

    test('renders link destinations once and drops images', () {
      expect(
        markdownToPlainText(
          '[Guide](https://example.com) <https://example.org> '
          '![secret](data:image/png;base64,AAA)',
        ),
        'Guide (https://example.com) https://example.org',
      );
    });

    test('renders table rows without Markdown dividers', () {
      expect(
        markdownToPlainText('| A | B |\n| --- | --- |\n| 1 | **two** |'),
        'A | B\n1 | two',
      );
    });

    test('keeps literal characters and turns HTML breaks into newlines', () {
      expect(
        markdownToPlainText('A & B <span>ok</span><br>2 < 3 > 1 and \$x\$'),
        'A & B ok\n2 < 3 > 1 and \$x\$',
      );
    });

    test('removes quote marks and keeps line breaks', () {
      expect(markdownToPlainText('> First  \n> second'), 'First\nsecond');
    });

    test('empty input stays empty', () {
      expect(markdownToPlainText(''), '');
    });
  });

  group('markdownToTextRuns', () {
    List<(String, MarkdownTextFormat)> runs(
      String source, {
      bool Function(String url)? showDestination,
    }) => [
      for (final run in markdownToTextRuns(
        source,
        showDestination: showDestination,
      ))
        (run.text, run.format),
    ];

    test('lays text out as the clipboard does, one run per look', () {
      const source =
          '# Title\n\n**Почему важно:** _soft_ ~~gone~~ `**code**` '
          '[Tide & Harbour](https://example.com)\n\n- one\n- two';
      expect(
        markdownToTextRuns(source).map((run) => run.text).join(),
        markdownToPlainText(source).replaceAll(' (https://example.com)', ''),
      );
      expect(runs(source), [
        ('Title', MarkdownTextFormat.bold),
        ('\n\n', MarkdownTextFormat.plain),
        ('Почему важно:', MarkdownTextFormat.bold),
        (' ', MarkdownTextFormat.plain),
        ('soft', MarkdownTextFormat.italic),
        (' ', MarkdownTextFormat.plain),
        ('gone', MarkdownTextFormat.strikethrough),
        (' ', MarkdownTextFormat.plain),
        ('**code**', MarkdownTextFormat.code),
        (' ', MarkdownTextFormat.plain),
        ('Tide & Harbour', MarkdownTextFormat.link),
        ('\n\n• one\n• two', MarkdownTextFormat.plain),
      ]);
    });

    test('nests formats and shows a destination only when asked', () {
      const source = '**See [the *guide*](https://example.com/g)**';
      expect(runs(source), [
        ('See ', MarkdownTextFormat.bold),
        ('the ', MarkdownTextFormat.bold | MarkdownTextFormat.link),
        (
          'guide',
          MarkdownTextFormat.bold |
              MarkdownTextFormat.link |
              MarkdownTextFormat.italic,
        ),
      ]);
      expect(runs(source, showDestination: (url) => url.endsWith('/g')).last, (
        ' (https://example.com/g)',
        MarkdownTextFormat.bold,
      ));
    });

    test('keeps a code block literal and collapses breaks across runs', () {
      const source = '```\n**x**\n\n\n```\n\n  `y`  ';
      expect(markdownToPlainText(source), '**x**\n\ny');
      expect(runs(source), [('**x**\n\ny', MarkdownTextFormat.code)]);
    });
  });
}
