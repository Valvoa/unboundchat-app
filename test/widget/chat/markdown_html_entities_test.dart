// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import 'helpers/hermes_news_fixture.dart';

// N21 (phone check 1.5.157): a Hermes source label read "Tide &amp;amp;
// Harbour" while the prose beside it read "Tide & Harbour".
const _source = 'https://tideandharbour.example.com/news/report';

final _answers = <({String name, String body})>[
  (
    name: 'inline-only',
    body:
        'Fish &amp; chips at Neum&#39;s port. **Источники:** '
        '[Tide &amp;amp; Harbour]($_source) · '
        '[AT&amp;T &quot;Newsroom&quot;](https://example.com/att)',
  ),
  (
    name: 'block',
    body:
        '## Summary\n\n- Fish &amp; chips at Neum&#39;s port.\n\n'
        '**Источники:** [Tide &amp;amp; Harbour]($_source) · '
        '[AT&amp;T &quot;Newsroom&quot;](https://example.com/att)',
  ),
];

void main() {
  const urlLauncherChannel = MethodChannel('plugins.flutter.io/url_launcher');
  final launched = <Object?>[];

  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
    launched.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(urlLauncherChannel, (call) async {
          if (call.method == 'launch') {
            launched.add((call.arguments as Map)['url']);
          }
          return true;
        });
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(urlLauncherChannel, null);
  });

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
    final buffer = StringBuffer();
    for (final element in find.byType(RichText).evaluate()) {
      buffer.write(
        (element.renderObject! as RenderParagraph).text.toPlainText(
          includePlaceholders: false,
        ),
      );
      buffer.write(' ');
    }
    for (final element in find.byType(EditableText).evaluate()) {
      buffer.write((element.widget as EditableText).controller.text);
      buffer.write(' ');
    }
    return buffer.toString();
  }

  for (final hermes in [false, true]) {
    for (final answer in _answers) {
      testWidgets('${answer.name} answers decode entities in prose and link '
          'labels (hermes=$hermes)', (tester) async {
        final text = await render(tester, answer.body, hermes: hermes);

        expect(text, contains('Fish & chips'));
        expect(text, contains("Neum's port"));
        expect(text, contains('Tide & Harbour'));
        expect(text, contains('AT&T "Newsroom"'));
        expect(text, isNot(contains('&amp;')));
        expect(text, isNot(contains('&quot;')));
        expect(text, isNot(contains('&#39;')));
      });
    }

    testWidgets('code keeps its entities literally (hermes=$hermes)', (
      tester,
    ) async {
      final text = await render(
        tester,
        'Escape it as `&amp;amp;` here.\n\n```html\n<p>&lt;b&gt;</p>\n```\n\n'
        'Then Tom &amp; Jerry.',
        hermes: hermes,
      );

      expect(text, contains('&amp;amp;'));
      expect(text, contains('&lt;b&gt;'));
      expect(text, contains('Tom & Jerry'));
    });

    testWidgets('a decoded reference never becomes markup (hermes=$hermes)', (
      tester,
    ) async {
      final text = await render(
        tester,
        'Compare a &lt;sub&gt;b&lt;/sub&gt; and &#42;not bold&#42; '
        '&amp;unknown; &bogus;',
        hermes: hermes,
      );

      expect(text, contains('a <sub>b</sub>'));
      expect(text, contains('*not bold*'));
      expect(text, contains('&unknown;'));
      expect(text, contains('&bogus;'));
    });

    // N21b (phone check 1.5.158): the label carries a literal "&", so the
    // answer has no reference and stays on the inline-only renderer. That
    // renderer read the label back as HTML: "Tide &amp; Harbour".
    testWidgets('an inline-only source label keeps its literal "&" '
        '(hermes=$hermes)', (tester) async {
      final text = await render(tester, hermesNewsItem, hermes: hermes);

      expect(text, contains('Источники: DEMO — Lighthouse Survey'));
      expect('Tide & Harbour'.allMatches(text), hasLength(3), reason: text);
      expect(text, isNot(contains('&amp;')));
      expect(text, isNot(contains('**')));
    });

    testWidgets('inline-only labels read literal "&", quotes and code '
        '(hermes=$hermes)', (tester) async {
      final text = await render(
        tester,
        'See [AT&T "Newsroom"](https://example.com/att) and '
        '[the `&amp;` escape](https://example.com/escape).',
        hermes: hermes,
      );

      expect(text, contains('See AT&T "Newsroom" and the &amp; escape.'));
      expect(text, isNot(contains('&quot;')));
    });
  }

  testWidgets(
    'a Hermes source label names its link to a screen reader and opens it',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await render(tester, hermesNewsItem, hermes: true);

      // The inline-only renderer gives each link span its own child node.
      final nodes = <SemanticsNode>[];
      void visit(SemanticsNode node) {
        nodes.add(node);
        node.visitChildren((child) {
          visit(child);
          return true;
        });
      }

      for (final view in tester.binding.renderViews) {
        visit(view.owner!.semanticsOwner!.rootSemanticsNode!);
      }
      final links = nodes
          .where((node) => node.getSemanticsData().flagsCollection.isLink)
          .map((node) => node.label)
          .toList();
      expect(links, [
        'DEMO — Lighthouse Survey',
        'DEMO — Island Lighthouses',
        'Tide & Harbour',
      ]);

      final link = nodes.singleWhere((node) => node.label == 'Tide & Harbour');
      link.owner!.performAction(link.id, SemanticsAction.tap);
      await tester.pumpAndSettle();
      expect(launched, [hermesNewsTideAndHarbourUrl]);
      semantics.dispose();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
