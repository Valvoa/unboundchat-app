// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/model_access_picker.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/radio_card.dart';

import '../../helpers/design_golden_harness.dart';

void main() {
  Future<void> pumpPicker(
    WidgetTester tester,
    ModelAccessDraft draft, {
    required bool enabled,
  }) => pumpDesignGolden(
    tester,
    brightness: Brightness.light,
    formFactor: DesignGoldenFormFactor.desktop,
    overrides: [selectedModelProvider.overrideWith((_) => null)],
    home: Scaffold(
      body: SingleChildScrollView(
        child: Column(
          children: [
            TextButton(onPressed: () {}, child: const Text('Before')),
            ModelAccessPicker(draft: draft, enabled: enabled),
            TextButton(onPressed: () {}, child: const Text('After')),
          ],
        ),
      ),
    ),
  );

  Future<void> focusBefore(WidgetTester tester) async {
    Focus.of(tester.element(find.text('Before'))).requestFocus();
    await tester.pump();
  }

  testWidgets('disabled choices are skipped by Tab and cannot activate', (
    tester,
  ) async {
    final draft = ModelAccessDraft(hasSavedOpenRouterKey: true);
    addTearDown(draft.dispose);
    await pumpPicker(tester, draft, enabled: false);
    await focusBefore(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(draft.kind, ModelAccessKind.savedOpenRouterKey);
    expect(Focus.of(tester.element(find.text('After'))).hasFocus, isTrue);
  });

  testWidgets('disabled choice callbacks cannot mutate the delivery draft', (
    tester,
  ) async {
    final draft = ModelAccessDraft(hasSavedOpenRouterKey: true);
    addTearDown(draft.dispose);
    await pumpPicker(tester, draft, enabled: false);
    tester
        .widget<RadioCard<ModelAccessKind>>(
          find.byKey(const ValueKey('model-access-subscription')),
        )
        .onChanged(ModelAccessKind.subscription);
    expect(draft.kind, ModelAccessKind.savedOpenRouterKey);
    expect(draft.provider, ModelProviders.openRouter);
  });

  testWidgets('Tab then Enter cannot change a disabled choice', (tester) async {
    final draft = ModelAccessDraft(hasSavedOpenRouterKey: true);
    addTearDown(draft.dispose);
    await pumpPicker(tester, draft, enabled: false);
    await focusBefore(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(draft.kind, ModelAccessKind.savedOpenRouterKey);
  });

  testWidgets('disabling a focused choice releases keyboard focus', (
    tester,
  ) async {
    final draft = ModelAccessDraft(hasSavedOpenRouterKey: true);
    addTearDown(draft.dispose);
    await pumpPicker(tester, draft, enabled: true);
    await focusBefore(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final content = find.descendant(
      of: find.byKey(const ValueKey('model-access-openRouterKey')),
      matching: find.byType(AnimatedContainer),
    );
    expect(Focus.of(tester.element(content)).hasFocus, isTrue);
    await pumpPicker(tester, draft, enabled: false);
    await tester.pump();
    final focus = Focus.of(tester.element(content));
    expect(focus.hasFocus, isFalse);
    expect(focus.canRequestFocus, isFalse);
    focus.requestFocus();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(draft.kind, ModelAccessKind.savedOpenRouterKey);
  });

  testWidgets('enabled choices retain Tab and Enter selection', (tester) async {
    final draft = ModelAccessDraft(hasSavedOpenRouterKey: true);
    addTearDown(draft.dispose);
    await pumpPicker(tester, draft, enabled: true);
    await focusBefore(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(draft.kind, ModelAccessKind.openRouterKey);
  });
}
