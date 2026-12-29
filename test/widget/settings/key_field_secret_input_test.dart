// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';

import '../../helpers/test_app.dart';

void main() {
  testWidgets('URL and secret inputs have the same frame height', (
    tester,
  ) async {
    final url = TextEditingController();
    final secret = TextEditingController();
    addTearDown(url.dispose);
    addTearDown(secret.dispose);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: Column(
            children: [
              KeyField(
                controller: url,
                obscure: false,
                showVisibilityToggle: false,
              ),
              KeyField(controller: secret),
            ],
          ),
        ),
      ),
    );
    final fields = find.byType(KeyField);
    expect(
      tester.getSize(fields.first).height,
      tester.getSize(fields.last).height,
    );
  });

  testWidgets('input text is vertically centred with and without the eye', (
    tester,
  ) async {
    final url = TextEditingController(text: 'http://127.0.0.1');
    final secret = TextEditingController(text: 'sk-secret');
    addTearDown(url.dispose);
    addTearDown(secret.dispose);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: Column(
            children: [
              KeyField(
                controller: url,
                obscure: false,
                showVisibilityToggle: false,
              ),
              KeyField(controller: secret),
            ],
          ),
        ),
      ),
    );
    for (var i = 0; i < 2; i++) {
      final field = find.byType(KeyField).at(i);
      final frame = tester.getRect(
        find.descendant(of: field, matching: find.byType(AnimatedContainer)),
      );
      final text = tester.getRect(
        find.descendant(of: field, matching: find.byType(EditableText)),
      );
      expect((text.center.dy - frame.center.dy).abs(), lessThan(1));
    }
  });

  testWidgets('plain URL input hides the eye and reports edits', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    final edits = <String>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: KeyField(
            controller: controller,
            obscure: false,
            showVisibilityToggle: false,
            keyboardType: TextInputType.url,
            onChanged: edits.add,
          ),
        ),
      ),
    );
    expect(find.byType(IconButton), findsNothing);
    expect(
      tester.widget<TextField>(find.byType(TextField)).keyboardType,
      TextInputType.url,
    );
    await tester.enterText(find.byType(TextField), 'https://example.test');
    expect(edits, ['https://example.test']);
  });

  testWidgets('revealing a secret keeps the password keyboard private', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: KeyField(controller: controller, label: 'Secret'),
        ),
      ),
    );

    TextField field() => tester.widget<TextField>(find.byType(TextField));
    expect(field().keyboardType, TextInputType.visiblePassword);
    expect(field().enableIMEPersonalizedLearning, isFalse);
    expect(field().autocorrect, isFalse);
    expect(field().enableSuggestions, isFalse);

    await tester.tap(find.byType(IconButton));
    await tester.pump();
    expect(field().obscureText, isFalse);
    expect(field().keyboardType, TextInputType.visiblePassword);
    expect(field().enableIMEPersonalizedLearning, isFalse);
  });
}
