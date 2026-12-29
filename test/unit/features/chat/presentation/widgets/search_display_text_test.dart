// SPDX-License-Identifier: MIT
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/markdown_plain_text.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/widgets/search_display_text.dart';

void main() {
  group('SearchDisplayText.markdown', () {
    test('shows only link labels even when the query is in a URL', () {
      const source =
          'Read **Tide & Harbour** at '
          '[Tide & Harbour](https://tideandharbour.example.com/a).';

      expect(
        SearchDisplayText.markdown(source, query: 'harbour').text,
        'Read Tide & Harbour at Tide & Harbour.',
      );
      expect(
        SearchDisplayText.markdown(
          source,
          query: 'TideAndHarbour.example.com',
        ).text,
        'Read Tide & Harbour at Tide & Harbour.',
      );
    });
  });

  group('rangeFrom', () {
    const source = 'One **needle**, [two needle](https://e.com) needle.';
    final display = SearchDisplayText.markdown(source, query: 'needle');

    SearchTextRange rawHit(int n) {
      final hit = SearchTextRange.literalMatches(source, 'needle')[n];
      return SearchTextRange(start: hit.start, end: hit.end);
    }

    test('keeps the n-th occurrence the n-th', () {
      expect(display.text, 'One needle, two needle needle.');
      for (var n = 0; n < 3; n++) {
        final moved = display.rangeFrom(source, rawHit(n))!;
        expect(display.text.substring(moved.start, moved.end), 'needle');
        expect(
          moved.start,
          SearchTextRange.literalMatches(display.text, 'needle')[n].start,
        );
      }
    });

    test('gives up when rendering hid an occurrence, or the range is bad', () {
      const hidden = 'A [needle](https://needle.example) needle';
      final shown = SearchDisplayText.markdown(hidden, query: 'needle');
      final inUrl = hidden.indexOf('needle.example');
      expect(
        shown.rangeFrom(hidden, SearchTextRange(start: inUrl, end: inUrl + 6)),
        isNull,
      );
      expect(
        display.rangeFrom(source, const SearchTextRange(start: 5, end: 999)),
        isNull,
      );
      expect(display.rangeFrom(source, null), isNull);
    });

    test('an unchanged text keeps the range as it is', () {
      final plain = SearchDisplayText.markdown('a needle', query: 'needle');
      const range = SearchTextRange(start: 2, end: 8);
      expect(plain.rangeFrom('a needle', range), same(range));
    });
  });

  test('slice cuts runs to the requested span', () {
    final display = SearchDisplayText.markdown(
      'plain **bold** tail',
      query: 'x',
    );
    final pieces = display.slice(3, 12);
    expect(pieces.map((piece) => piece.text), ['in ', 'bold', ' t']);
    expect(pieces.map((piece) => piece.format), [
      MarkdownTextFormat.plain,
      MarkdownTextFormat.bold,
      MarkdownTextFormat.plain,
    ]);
  });

  test('searchRunStyle keeps highlighted links and code legible', () {
    const link = Color(0xff0000ff);
    const tint = Color(0x10000000);
    final format = MarkdownTextFormat.link | MarkdownTextFormat.code;

    expect(
      searchRunStyle(MarkdownTextFormat.plain, linkColor: link, codeTint: tint),
      isNull,
    );
    final shown = searchRunStyle(format, linkColor: link, codeTint: tint)!;
    expect(shown.color, link);
    expect(shown.decoration, TextDecoration.underline);
    expect(shown.backgroundColor, tint);

    final highlighted = searchRunStyle(
      format,
      linkColor: link,
      codeTint: tint,
      highlighted: true,
    )!;
    expect(highlighted.color, isNull);
    expect(highlighted.decoration, isNull);
    expect(highlighted.backgroundColor, isNull);
    expect(highlighted.fontFamily, shown.fontFamily);
  });
}
