// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble_markdown_cleanup.dart';

void main() {
  group('prepareSourceMarkdown', () {
    test('footnote markers and definitions become citation badges', () {
      expect(
        prepareSourceMarkdown(
          'Fines apply.[^2]\n\n[^1]: https://a.example/1\n'
          '  [2]: https://a.example/2 "Agency"',
        ),
        'Fines apply.[2]\n\n[1] https://a.example/1\n'
        '  [2] https://a.example/2 "Agency"',
      );
    });

    test('autolinks lose the angle brackets the renderer would print', () {
      expect(
        prepareSourceMarkdown('- <https://www.enac.gov.it/a>'),
        '- https://www.enac.gov.it/a',
      );
    });

    test('code keeps its literal source syntax', () {
      const source =
          '```\n[^1]: https://a.example\n<https://b.example>\n```\n'
          'Inline `[^2]` and `<https://c.example>`.';
      expect(prepareSourceMarkdown(source), source);
    });
  });

  group('cleanBrokenMarkdownLinks', () {
    test('a link without a label is named by its host', () {
      expect(
        cleanBrokenMarkdownLinks(
          '- [](https://www.enac.gov.it/a)\n'
          '- [ ](https://d-flight.it/b) · [**](mailto:office@example.com)',
        ),
        '- [enac.gov.it](https://www.enac.gov.it/a)\n'
        '- [d-flight.it](https://d-flight.it/b) · '
        '[mailto:office@example.com](mailto:office@example.com)',
      );
    });

    test('an image without alt text is left alone', () {
      expect(
        cleanBrokenMarkdownLinks('![](https://a.example/p.png)'),
        '![](https://a.example/p.png)',
      );
    });

    test('list items left empty are dropped, not drawn as bullets', () {
      expect(
        cleanBrokenMarkdownLinks(
          '**Sources:**\n- []()\n- **  **\n-   \n1.\n- kept\n'
          '    - \n2. also kept',
        ),
        '**Sources:**\n- kept\n2. also kept',
      );
    });

    test('rules, empty lines and code are not list items', () {
      const source = 'Para\n\n---\n* * *\n```\n- \n```\nEnd';
      expect(cleanBrokenMarkdownLinks(source), source);
    });
  });
}
