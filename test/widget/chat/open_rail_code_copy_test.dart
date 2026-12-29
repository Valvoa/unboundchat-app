// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/chat/data/providers/chat_utility_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/shared_code_block.dart';

import '../../helpers/test_app.dart';

class _Clipboard extends Mock implements ChatClipboardController {}

void main() {
  testWidgets('the terminal newline is copied without an extra numbered row', (
    tester,
  ) async {
    final clipboard = _Clipboard();
    const raw = 'print(1);\n';
    when(() => clipboard.copyPlainText(raw)).thenAnswer((_) async {});
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatClipboardControllerProvider.overrideWithValue(clipboard),
        ],
        child: const Scaffold(
          body: SharedCodeBlock(
            language: 'dart',
            code: raw,
            selectableBody: true,
          ),
        ),
      ),
    );
    expect(find.text('2'), findsNothing);
    final code = tester.widget<SelectableText>(find.byType(SelectableText));
    expect(code.data ?? code.textSpan!.toPlainText(), 'print(1);');
    await tester.tap(find.byKey(const ValueKey('hermes-rich-code-copy-dart')));
    await tester.pump();
    verify(() => clipboard.copyPlainText(raw)).called(1);
    await tester.pump(const Duration(seconds: 3));
  });

  setUp(initTestPreferences);

  testWidgets('code controls activate through semantic taps', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final clipboard = _Clipboard();
      const raw = 'print(1);';
      when(() => clipboard.copyPlainText(raw)).thenAnswer((_) async {});
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            chatClipboardControllerProvider.overrideWithValue(clipboard),
          ],
          child: const Scaffold(
            body: SharedCodeBlock(language: 'dart', code: raw),
          ),
        ),
      );

      final wrap = find.byKey(const ValueKey('hermes-rich-code-wrap-dart'));
      final copy = find.byKey(const ValueKey('hermes-rich-code-copy-dart'));
      final block = find.byType(SharedCodeBlock);
      final scroll = find.descendant(
        of: block,
        matching: find.byType(SingleChildScrollView),
      );
      expect(scroll, findsOneWidget);
      for (final wrapped in [true, false]) {
        final node = tester.getSemantics(wrap);
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
        node.owner!.performAction(node.id, SemanticsAction.tap);
        await tester.pump();
        expect(scroll, wrapped ? findsNothing : findsOneWidget);
      }

      final node = tester.getSemantics(copy);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pump();
      verify(() => clipboard.copyPlainText(raw)).called(1);
      expect(
        find.descendant(of: copy, matching: find.byIcon(AppIcons.check)),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 3));
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('code copy check returns to copy after 1400 ms', (tester) async {
    final clipboard = _Clipboard();
    when(() => clipboard.copyPlainText('print(1);')).thenAnswer((_) async {});
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatClipboardControllerProvider.overrideWithValue(clipboard),
        ],
        child: const Scaffold(
          body: SharedCodeBlock(language: 'dart', code: 'print(1);'),
        ),
      ),
    );
    final copy = find.byKey(const ValueKey('hermes-rich-code-copy-dart'));
    await tester.tap(copy);
    await tester.pump();
    expect(
      find.descendant(of: copy, matching: find.byIcon(AppIcons.check)),
      findsOneWidget,
    );
    await tester.pump(const Duration(milliseconds: 1399));
    expect(
      find.descendant(of: copy, matching: find.byIcon(AppIcons.check)),
      findsOneWidget,
    );
    await tester.pump(const Duration(milliseconds: 1));
    expect(
      find.descendant(of: copy, matching: find.byIcon(AppIcons.copy)),
      findsOneWidget,
    );
  });

  testWidgets('RTL code body starts at the left edge of its scroll area', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('ar'),
        overrides: const [],
        child: const Scaffold(
          body: SizedBox(
            width: 400,
            child: SharedCodeBlock(language: 'dart', code: 'print(1);'),
          ),
        ),
      ),
    );
    final block = find.byKey(const ValueKey('hermes-rich-code-dart'));
    final body = find.byKey(const ValueKey('hermes-rich-code-body-dart'));
    expect(
      tester.getTopLeft(body).dx - tester.getTopLeft(block).dx,
      closeTo(30, 1),
    );
  });
}
