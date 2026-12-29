// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_empty_state.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_greeting.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/list_stagger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

GreetingGlyphPainter _greetingPainter(WidgetTester tester) =>
    tester
            .widget<CustomPaint>(
              find
                  .descendant(
                    of: find.byType(AnimatedGreeting),
                    matching: find.byType(CustomPaint),
                  )
                  .first,
            )
            .painter!
        as GreetingGlyphPainter;

List<double> _characterOpacity(WidgetTester tester) =>
    _greetingPainter(tester).progress;

void main() {
  setUp(initTestPreferences);

  testWidgets('greeting reveals in order while suggestion cards stagger', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          chatNowProvider.overrideWithValue(DateTime(2026, 9, 28, 8)),
        ],
        child: const Scaffold(body: ChatEmptyState(hasModel: true)),
      ),
    );

    final initial = _characterOpacity(tester);
    expect(initial.first, lessThan(1));
    expect(initial.last, lessThan(1));
    expect(
      tester
          .widgetList<StaggeredReveal>(find.byType(StaggeredReveal))
          .map((reveal) => reveal.index),
      [8, 9, 10, 11],
    );

    await tester.pump(const Duration(milliseconds: 600));
    final middle = _characterOpacity(tester);
    expect(middle.first, 1);
    expect(middle.last, lessThan(1));
    expect(middle[1], lessThan(1));

    await tester.pump(const Duration(seconds: 2));
    expect(_characterOpacity(tester).every((opacity) => opacity == 1), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('joined scripts stay one shaped paragraph', (tester) async {
    for (final text in ['مرحبا بالعالم', 'नमस्ते दुनिया', 'สวัสดีครับ']) {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: AnimatedGreeting(
              greeting: text,
              name: null,
              style: const TextStyle(fontSize: 32, color: Colors.black),
              nameColor: Colors.blue,
            ),
          ),
        ),
      );
      expect(_greetingPainter(tester).paragraph.text!.toPlainText(), text);
      expect(_greetingPainter(tester).progress.length, text.characters.length);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('reduced motion shows the full greeting immediately', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          chatNowProvider.overrideWithValue(DateTime(2026, 9, 28, 8)),
        ],
        child: const MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: Scaffold(body: ChatEmptyState(hasModel: true)),
        ),
      ),
    );

    expect(_characterOpacity(tester).every((opacity) => opacity == 1), isTrue);
  });
}
