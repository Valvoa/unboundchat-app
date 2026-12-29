// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/assistant_remote_image.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/image_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/lightweight_markdown.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets('mixed answer keeps its table, bold, citation and image consent', (
    tester,
  ) async {
    await initTestPreferences();
    final opened = <String>[];
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'launch') {
            opened.add((call.arguments as Map)['url'] as String);
          }
          return true;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [...overrides, ...streamOverrides(settled: true)],
        child: Scaffold(
          body: SingleChildScrollView(
            child: MessageBubble(
              message: buildTestMessage(
                role: MessageRole.assistant,
                content:
                    '**1 January 2026**\n\n| Country | People |\n|---|---:|\n| Germany | 83 |\n\n[Eurostat](https://ec.europa.eu/eurostat)\n\n![Population](https://images.example/population.png)\n\n[Empty source]()',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(GeneratedImageBubble), findsNothing);
    expect(find.byType(TextBubble), findsOneWidget);
    expect(find.byType(Table), findsWidgets);
    final markdown = tester.widget<GptMarkdown>(find.byType(GptMarkdown));
    expect(
      markdown.data,
      contains('[Eurostat](https://ec.europa.eu/eurostat)'),
    );
    expect(markdown.data, contains('Empty source'));
    expect(markdown.data, isNot(contains('[Empty source]()')));
    expect(
      find.textContaining('Empty source', findRichText: true),
      findsWidgets,
    );
    expect(find.text('Eurostat', findRichText: true), findsOneWidget);
    var bold = false;
    for (final rich in tester.widgetList<RichText>(find.byType(RichText))) {
      rich.text.visitChildren((span) {
        if (span is TextSpan &&
            span.text == '1 January 2026' &&
            span.style?.fontWeight == FontWeight.bold) {
          bold = true;
        }
        return true;
      });
    }
    expect(bold, isTrue);
    await tester.tap(find.text('Eurostat', findRichText: true));
    await tester.pumpAndSettle();
    expect(opened, ['https://ec.europa.eu/eurostat']);
    expect(find.byType(AssistantRemoteImage), findsOneWidget);
    expect(find.text('Tap to load image'), findsOneWidget);
  });

  testWidgets('explicit generated image still uses the image bubble', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [...overrides, ...streamOverrides(settled: true)],
        child: Scaffold(
          body: SingleChildScrollView(
            child: MessageBubble(
              message: buildTestMessage(
                role: MessageRole.assistant,
                content:
                    '**Created** [Source](https://example.com/source)\n\n![Generated Image](https://images.example/result.png)',
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(GeneratedImageBubble), findsOneWidget);
    expect(find.byType(TextBubble), findsOneWidget);
    final caption = tester.widget<SelectableText>(
      find.descendant(
        of: find.byType(TextBubble),
        matching: find.byType(SelectableText),
      ),
    );
    expect(caption.textSpan!.toPlainText(), 'Created Source');
    expect(
      tester
          .widget<LightweightMarkdown>(find.byType(LightweightMarkdown))
          .content,
      contains('[Source](https://example.com/source)'),
    );
    expect(find.text('Tap to load image'), findsOneWidget);
  });

  testWidgets('empty image is omitted and empty citation is plain text', (
    tester,
  ) async {
    await initTestPreferences();
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: TextBubble.content(
            content: 'Before ![empty image]() [empty citation]() After',
            isUser: false,
          ),
        ),
      ),
    );
    final text = tester.widget<SelectableText>(
      find.descendant(
        of: find.byType(LightweightMarkdown),
        matching: find.byType(SelectableText),
      ),
    );
    expect(text.textSpan!.toPlainText(), contains('empty citation'));
    expect(text.textSpan!.toPlainText(), isNot(contains('empty image')));
    expect(text.textSpan!.toPlainText(), isNot(contains('[empty citation]()')));
  });

  testWidgets('empty link syntax inside code stays literal', (tester) async {
    await initTestPreferences();
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: TextBubble.content(
            content: 'Keep `[source]()` and `[]()` as code. [empty]()',
            isUser: false,
          ),
        ),
      ),
    );
    expect(find.text('[source]()'), findsOneWidget);
    expect(find.text('[]()'), findsOneWidget);
    expect(
      find.textContaining('as code. empty', findRichText: true),
      findsWidgets,
    );
    expect(
      find.ancestor(
        of: find.text('[source]()'),
        matching: find.byType(SelectionArea),
      ),
      findsWidgets,
    );
  });

  test('image companion text keeps citation and bare link URLs', () {
    expect(
      MessageBubble.getCleanTextContent(
        '[Source](https://example.com/page)\nhttps://example.com/more\n![image](https://example.com/image.png)',
      ),
      '[Source](https://example.com/page)\nhttps://example.com/more',
    );
  });
}
