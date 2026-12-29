// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/shared/widgets/linear_markdown_components.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

const _heading = '---\n\n**Официальные источники:**\n';
const _enac = 'https://www.enac.gov.it/a';
const _dflight = 'https://www.d-flight.it/b';
const _easa = 'https://www.easa.europa.eu/c';

// N16b (phone check 1.5.156): a Hermes answer ended in "Официальные
// источники:" over a row of bare dots. Every plausible Hermes source-list
// shape must show what each source is, and no bullet may be empty.
final _cases = <({String name, String body, List<String> shows, int bullets})>[
  (
    name: 'links without labels',
    body: '- [](https://www.enac.gov.it/a)\n- [ ](https://www.d-flight.it/b)',
    shows: ['enac.gov.it', 'd-flight.it'],
    bullets: 2,
  ),
  (
    name: 'autolinks',
    body: '- <$_enac>\n- <$_dflight>',
    shows: [_enac, _dflight],
    bullets: 2,
  ),
  (
    name: 'bold labels',
    body: '- [**ENAC**]($_enac)\n- [**D-Flight**]($_dflight)',
    shows: ['ENAC', 'D-Flight'],
    bullets: 2,
  ),
  (
    name: 'footnote definitions',
    body: '[^1]: $_enac\n[^2]: $_dflight',
    shows: ['enac.gov.it', 'd-flight.it'],
    bullets: 0,
  ),
  (
    name: 'reference definitions',
    body: '[1]: $_enac\n[2]: $_dflight',
    shows: ['enac.gov.it', 'd-flight.it'],
    bullets: 0,
  ),
  (
    name: 'numbered bare URLs',
    body: '[1] $_enac\n[2] $_dflight',
    shows: ['enac.gov.it', 'd-flight.it'],
    bullets: 0,
  ),
  (
    name: 'one dotted line of numbered URLs',
    body: '[1] $_enac · [2] $_dflight · [3] $_easa',
    shows: [_enac, _dflight, _easa],
    bullets: 0,
  ),
  (
    name: 'one dotted line of numbered titles',
    body: '[1] [ENAC]($_enac) · [2] [D-Flight]($_dflight)',
    shows: ['ENAC', 'D-Flight'],
    bullets: 0,
  ),
  (
    name: 'one dotted line of unlabelled links',
    body: '[]($_enac) · []($_dflight) · []($_easa)',
    shows: ['enac.gov.it', 'd-flight.it', 'easa.europa.eu'],
    bullets: 0,
  ),
  (
    name: 'numbered titled list',
    body: '- [1] [ENAC]($_enac)\n- [2] [D-Flight]($_dflight)\n- []()',
    shows: ['enac.gov.it', 'd-flight.it'],
    bullets: 0,
  ),
];

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  Future<String> render(
    WidgetTester tester,
    String content, {
    required bool hermes,
  }) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 900,
              child: TextBubble(
                message: buildTestMessage(
                  role: MessageRole.assistant,
                  content: content,
                ),
                isUser: false,
                selectionOwnedByAncestor: hermes,
                richContentPolicy: hermes
                    ? MessageTextRichContentPolicy.nativeUi
                    : MessageTextRichContentPolicy.full,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return [
      for (final element in find.byType(RichText).evaluate())
        (element.renderObject! as RenderParagraph).text.toPlainText(
          includePlaceholders: false,
        ),
    ].join(' ');
  }

  for (final hermes in [true, false]) {
    for (final sample in _cases) {
      testWidgets('${sample.name} stay readable (hermes=$hermes)', (
        tester,
      ) async {
        final text = await render(
          tester,
          '$_heading${sample.body}',
          hermes: hermes,
        );
        expect(text, contains('Официальные источники:'));
        for (final visible in sample.shows) {
          expect(text, contains(visible), reason: sample.body);
        }
        expect(text, isNot(contains('<')), reason: sample.body);
        expect(find.byType(MarkdownListMarker), findsNWidgets(sample.bullets));
      });
    }

    testWidgets('a citation marker no longer swallows the text up to a later '
        'link (hermes=$hermes)', (tester) async {
      final text = await render(
        tester,
        '# Note\n\nThe bridge opened in 2022 [1]. See '
        '[Wikipedia](https://en.wikipedia.org/wiki/X) for more.',
        hermes: hermes,
      );
      expect(text, contains('The bridge opened in 2022'));
      expect(text, contains('. See '));
      expect(text, contains('Wikipedia'));
      expect(text, contains('for more.'));
      expect(find.text('1'), findsOneWidget);
    });
  }
}
