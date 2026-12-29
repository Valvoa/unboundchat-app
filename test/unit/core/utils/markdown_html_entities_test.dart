// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/markdown_plain_text.dart';
import 'package:unboundchat/core/utils/markdown_inline_link.dart';

void main() {
  test('inline link titles keep literal ampersands, angles and quotes', () {
    final link = parseMarkdownInlineLink(
      '[Tide & Harbour](https://example.com "Tide &amp; Harbour &lt;news&gt; &quot;now&quot;")',
      0,
    )!;
    expect(link.title, 'Tide & Harbour <news> "now"');
    expect(link.label, 'Tide & Harbour');
  });

  test('title decoding keeps literal entity text and Markdown punctuation', () {
    final link = parseMarkdownInlineLink(
      '[label](https://example.com "**Title** &amp;lt;tag&amp;gt;")',
      0,
    )!;
    expect(link.title, '**Title** &lt;tag&gt;');
  });

  group('markdownToPlainText character references', () {
    test('copies a title escaped twice as its text', () {
      expect(
        markdownToPlainText(
          'Source: [Tide &amp;amp; Harbour](https://example.com) · '
          'Don&amp;#39;t &amp;quot;panic&amp;quot;',
        ),
        'Source: Tide & Harbour (https://example.com) · Don\'t "panic"',
      );
    });

    test('keeps references in code and an escaped "&lt;" literal', () {
      expect(
        markdownToPlainText('`&amp;amp;` and &amp;lt;b&amp;gt;'),
        '&amp;amp; and &lt;b&gt;',
      );
    });
  });

  // N21b (phone check 1.5.158): the inline-only renderer took its link label
  // from the parser's HTML output, so "Tide & Harbour" read "Tide &amp;
  // Harbour".
  group('markdownInlineText', () {
    test('keeps literal characters a label holds', () {
      expect(markdownInlineText('Tide & Harbour'), 'Tide & Harbour');
      expect(
        markdownInlineText('AT&T "Newsroom" <b> 5 > 3'),
        'AT&T "Newsroom" <b> 5 > 3',
      );
    });

    test('drops emphasis and reads references, twice-escaped ones too', () {
      expect(markdownInlineText('**Tide** &amp; _Harbour_'), 'Tide & Harbour');
      expect(markdownInlineText('Tide &amp;amp; Harbour'), 'Tide & Harbour');
      expect(markdownInlineText(r'\[1\] Title'), '[1] Title');
    });

    test('keeps code literal and the "&amp;lt;" rule', () {
      expect(markdownInlineText('`&amp;amp;` and `<b>`'), '&amp;amp; and <b>');
      expect(markdownInlineText('&amp;lt;b&amp;gt;'), '&lt;b&gt;');
    });
  });

  group('decodeHtmlEntities', () {
    test('decodes named and numeric references', () {
      expect(
        decodeHtmlEntities(
          'Fish &amp; chips &#39;n&#x27; &quot;more&quot; '
          '&eacute;t&eacute; &mdash; &lt;b&gt;',
        ),
        'Fish & chips \'n\' "more" été — <b>',
      );
    });

    test('reads a second layer only over escapes HTML produces', () {
      expect(decodeHtmlEntities('Tide &amp;amp; Harbour'), 'Tide & Harbour');
      expect(decodeHtmlEntities('Don&amp;#39;t'), "Don't");
      expect(decodeHtmlEntities('&amp;lt;b&amp;gt;'), '&lt;b&gt;');
      expect(decodeHtmlEntities('&amp;amp;amp;'), '&amp;');
    });

    test('leaves unknown names and control characters literal', () {
      expect(
        decodeHtmlEntities('&bogus; &amp;bogus; &#7; &#x80;'),
        '&bogus; &bogus; &#7; &#x80;',
      );
      expect(decodeHtmlEntities('AT&T & co'), 'AT&T & co');
    });

    test('hasHtmlCharacterReference ignores code and unknown names', () {
      expect(hasHtmlCharacterReference('Fish &amp; chips'), isTrue);
      expect(hasHtmlCharacterReference('Escape `&amp;` here'), isFalse);
      expect(hasHtmlCharacterReference('```\n&lt;p&gt;\n```'), isFalse);
      expect(hasHtmlCharacterReference('AT&T &bogus;'), isFalse);
    });
  });
}
