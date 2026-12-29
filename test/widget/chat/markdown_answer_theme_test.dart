// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = true;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  testWidgets('accent changes refresh Markdown ink and keep code wrapping', (
    tester,
  ) async {
    const source =
        '# Note\n\n> Keep a quiet morning.\n\nSee [Website](https://example.com/guide).\n\n[1] [Source](https://other.example/guide)\n\n```plain\nvalue = 1\n```';
    Widget subject(Color seed) => createTestApp(
      overrides: const [],
      theme: AppTheme.fromSeed(seed, Brightness.dark),
      child: const Scaffold(
        body: SingleChildScrollView(
          child: TextBubble.content(content: source, isUser: false),
        ),
      ),
    );
    const blue = AccentPresets.defaultSeed;
    final amber = AccentPresets.all
        .firstWhere((preset) => preset.name == 'Amber')
        .color;
    Color circleFill() {
      final circle = tester.widget<Container>(
        find.byWidgetPredicate(
          (widget) =>
              widget is Container &&
              widget.constraints?.maxWidth == 18 &&
              widget.constraints?.maxHeight == 18 &&
              widget.decoration is BoxDecoration &&
              (widget.decoration! as BoxDecoration).shape == BoxShape.circle,
        ),
      );
      return (circle.decoration! as BoxDecoration).color!;
    }

    Color quoteFill() {
      final quote = tester.widget<Container>(
        find.byWidgetPredicate(
          (widget) =>
              widget is Container &&
              widget.decoration is BoxDecoration &&
              (widget.decoration! as BoxDecoration).gradient is LinearGradient,
        ),
      );
      return ((quote.decoration! as BoxDecoration).gradient! as LinearGradient)
          .colors
          .first;
    }

    Color linkInk() {
      final rich = tester
          .widgetList<RichText>(find.byType(RichText))
          .singleWhere((widget) => widget.text.toPlainText() == 'Website');
      Color? color;
      rich.text.visitChildren((span) {
        if (span is TextSpan && span.text == 'Website') {
          color = span.style?.color;
        }
        return true;
      });
      return color!;
    }

    await tester.pumpWidget(subject(blue));
    await tester.pumpAndSettle();
    final blueChroma = AppChroma.from(brightness: Brightness.dark, seed: blue);
    expect(circleFill(), blueChroma.accentContainer);
    expect(quoteFill(), blueChroma.accentContainer);
    expect(linkInk(), blueChroma.accentInk);
    await tester.tap(find.byKey(const ValueKey('chat-code-wrap-plain')));
    await tester.pump();
    final code = find.byKey(const ValueKey('chat-code-plain'));
    expect(
      find.descendant(of: code, matching: find.byType(SingleChildScrollView)),
      findsNothing,
    );
    await tester.pumpWidget(subject(amber));
    await tester.pumpAndSettle();
    final amberChroma = AppChroma.from(
      brightness: Brightness.dark,
      seed: amber,
    );
    expect(circleFill(), amberChroma.accentContainer);
    expect(quoteFill(), amberChroma.accentContainer);
    expect(linkInk(), amberChroma.accentInk);
    expect(
      find.descendant(of: code, matching: find.byType(SingleChildScrollView)),
      findsNothing,
    );
  });
}
