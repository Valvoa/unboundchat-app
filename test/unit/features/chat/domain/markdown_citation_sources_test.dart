// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/markdown_citation_sources.dart';

void main() {
  group('markdownCitationSources', () {
    test('a text without markers resolves nothing', () {
      expect(
        markdownCitationSources('See [Wikipedia](https://en.wikipedia.org).'),
        isEmpty,
      );
    });

    test('a numbered link label names its marker (phone check N13)', () {
      expect(
        markdownCitationSources(
          'The bridge bypasses Neum. [1]\n\n'
          'Source: [1 — Pelješac Bridge, Wikipedia]'
          '(https://en.wikipedia.org/wiki/Pelje%C5%A1ac_Bridge)\n\n'
          '![Bridge](https://upload.wikimedia.org/bridge.jpg)',
        ),
        {1: 'https://en.wikipedia.org/wiki/Pelje%C5%A1ac_Bridge'},
      );
    });

    test('label numbering forms', () {
      expect(
        markdownCitationSources(
          'Claims [1] [2] [3] [4] [5].\n\n'
          '[1. First](https://a.example/1) '
          '[[2] Second](https://a.example/2) '
          '[3](https://a.example/3) '
          '[4: Fourth](https://a.example/4) '
          '[5) Fifth](https://a.example/5)',
        ),
        {
          1: 'https://a.example/1',
          2: 'https://a.example/2',
          3: 'https://a.example/3',
          4: 'https://a.example/4',
          5: 'https://a.example/5',
        },
      );
    });

    test('a quantity in a label is not a marker', () {
      expect(
        markdownCitationSources(
          'Read [1] and [10].\n\n'
          '[10 best beaches](https://a.example/beaches) and '
          '[1.5 million visitors](https://a.example/visitors) and '
          '[Official](https://a.example/official)',
        ),
        // Nothing in the text numbers a source, so the Links order applies.
        {
          1: 'https://a.example/beaches',
          2: 'https://a.example/visitors',
          3: 'https://a.example/official',
        },
      );
    });

    test('definition lines win over everything else', () {
      expect(
        markdownCitationSources(
          'Claim [1] and [2].\n\n'
          '[1 — Wrong](https://wrong.example)\n\n'
          '[1]: https://right.example/one "Title"\n'
          '[^2]: Agency page https://right.example/two.',
        ),
        {1: 'https://right.example/one', 2: 'https://right.example/two'},
      );
    });

    test('a marker written before its source, and ordered source lists', () {
      expect(
        markdownCitationSources(
          'Fines apply [9].\n\n**Sources:**\n'
          '[1] https://www.enac.gov.it/a · [2] https://www.d-flight.it/b\n'
          '- [3] [EASA](https://www.easa.europa.eu/c)\n'
          '9. [Law](https://law.example/9)',
        ),
        {
          1: 'https://www.enac.gov.it/a',
          2: 'https://www.d-flight.it/b',
          3: 'https://www.easa.europa.eu/c',
          9: 'https://law.example/9',
        },
      );
    });

    test('a marker followed by prose or another marker is no source', () {
      expect(
        markdownCitationSources(
          '[1] explains it, [2] [3] https://a.example/three',
        ),
        {3: 'https://a.example/three'},
      );
    });

    test('without explicit numbering, marker n is the n-th Links chip', () {
      const text =
          'First [1], second [2].\n\n'
          'Read https://b.example/bare and [A](https://a.example/a).';
      expect(messageLinkUrls(text), [
        'https://a.example/a',
        'https://b.example/bare',
      ]);
      expect(markdownCitationSources(text), {
        1: 'https://a.example/a',
        2: 'https://b.example/bare',
      });
    });

    test('a definition inside code defines nothing', () {
      expect(
        markdownCitationSources(
          'Claim [1].\n\n```\n[1]: https://code.example/x\n```\n\n'
          'Also `[1] https://code.example/y`.\n\n'
          '[1 — Real](https://real.example/z)',
        ),
        {1: 'https://real.example/z'},
      );
    });

    for (final fence in ['```', '~~~']) {
      test('positional sources exclude $fence code examples', () {
        final text =
            'Claim [1].\n\n$fence markdown\n'
            '[Example](https://example.invalid)\n$fence\n\n'
            '[Real source](https://real.example/source)';

        expect(markdownCitationSources(text), {
          1: 'https://real.example/source',
        });
        expect(messageLinkUrls(text), ['https://real.example/source']);
      });
    }

    test('positional sources exclude inline code and preserve Links order', () {
      const text =
          'Claims [1] and [2].\n\n'
          '`[Example](https://example.invalid/link)` and '
          '``https://example.invalid/bare``\n\n'
          'Read https://real.example/bare and '
          '[Real source](https://real.example/link), then '
          '[Repeated source](https://real.example/link).';

      expect(markdownCitationSources(text), {
        1: 'https://real.example/link',
        2: 'https://real.example/bare',
      });
      expect(messageLinkUrls(text), [
        'https://real.example/link',
        'https://real.example/bare',
      ]);
    });

    test('an unclosed code example supplies no positional sources', () {
      const text =
          'Claim [1].\n\n```markdown\n'
          '[Example](https://example.invalid/link)\n'
          'https://example.invalid/bare';

      expect(markdownCitationSources(text), isEmpty);
      expect(messageLinkUrls(text), isEmpty);
    });

    test('Links extraction excludes code without needing citation markers', () {
      const text =
          'Example `[Link](https://example.invalid/link)`.\n\n'
          '```text\nhttps://example.invalid/bare\n```\n\n'
          '[Real source](https://real.example/source)';

      expect(messageLinkUrls(text), ['https://real.example/source']);
    });

    test('only web destinations resolve', () {
      expect(
        markdownCitationSources(
          'Claim [1].\n\n[1 — Mail](mailto:a@example.com)',
        ),
        isEmpty,
      );
    });
  });

  group('hasResolvableCitationMarker', () {
    const sources = {1: 'https://a.example/a', 2: 'https://b.example/b'};

    test('a plain marker with a source needs badges', () {
      expect(
        hasResolvableCitationMarker('Opened in 2022.[1]', sources),
        isTrue,
      );
      expect(hasResolvableCitationMarker('Opened.[^2]', sources), isTrue);
    });

    test('markers without a source, link labels and code do not', () {
      expect(hasResolvableCitationMarker('Opened.[3]', sources), isFalse);
      expect(
        hasResolvableCitationMarker('See [1](https://a.example/a).', sources),
        isFalse,
      );
      expect(
        hasResolvableCitationMarker('Run `a[1]` twice.', sources),
        isFalse,
      );
      expect(hasResolvableCitationMarker('Opened.[1]', const {}), isFalse);
    });
  });
}
