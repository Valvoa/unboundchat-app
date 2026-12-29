// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/chat/data/providers/chat_utility_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/code_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/shared_code_block.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_only_code_block.dart';

import '../../helpers/test_app.dart';

class _Clipboard extends Mock implements ChatClipboardController {}

const _multilineUnicodeCode =
    'echo "héllo"\n'
    'echo "wörld 🚀"\n'
    'ls -la /tmp/ünïcode-dir';

Widget _pump(
  ChatClipboardController clipboard, {
  String language = 'bash',
  String code = _multilineUnicodeCode,
}) {
  return createTestApp(
    overrides: [chatClipboardControllerProvider.overrideWithValue(clipboard)],
    child: Scaffold(
      body: TextOnlyCodeBlock(language: language, code: code),
    ),
  );
}

void main() {
  setUp(initTestPreferences);

  testWidgets('ordinary code copies exact text and exposes wrap controls', (
    tester,
  ) async {
    final clipboard = _Clipboard();
    when(
      () => clipboard.copyPlainText(_multilineUnicodeCode),
    ).thenAnswer((_) async {});
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatClipboardControllerProvider.overrideWithValue(clipboard),
        ],
        child: const Scaffold(
          body: CodeBubble(language: 'bash', code: _multilineUnicodeCode),
        ),
      ),
    );

    final copy = find.byKey(const ValueKey('chat-code-copy-bash'));
    final wrap = find.byKey(const ValueKey('chat-code-wrap-bash'));
    expect(find.byType(SelectableText), findsOneWidget);
    expect(tester.getSemantics(copy).label, 'Copy');
    expect(tester.getSemantics(wrap).label, 'Expand');
    expect(find.byType(SingleChildScrollView), findsOneWidget);
    expect(tester.getSize(copy).shortestSide, greaterThanOrEqualTo(44));
    expect(tester.getSize(wrap).shortestSide, greaterThanOrEqualTo(44));
    await tester.tap(copy);
    await tester.pump();
    verify(() => clipboard.copyPlainText(_multilineUnicodeCode)).called(1);
    await tester.tap(wrap);
    await tester.pump();
    expect(tester.getSemantics(wrap).label, 'Collapse');
    expect(find.byType(SingleChildScrollView), findsNothing);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('ordinary and Hermes chat render the same code component', (
    tester,
  ) async {
    final clipboard = _Clipboard();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatClipboardControllerProvider.overrideWithValue(clipboard),
        ],
        child: const Scaffold(
          body: Column(
            children: [
              CodeBubble(language: 'dart', code: 'print(1);'),
              TextOnlyCodeBlock(language: 'dart', code: 'print(1);'),
            ],
          ),
        ),
      ),
    );

    expect(find.byType(SharedCodeBlock), findsNWidgets(2));
    expect(find.byKey(const ValueKey('chat-code-copy-dart')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('hermes-rich-code-copy-dart')),
      findsOneWidget,
    );
  });

  testWidgets(
    'copy places the exact raw multi-line unicode code on the clipboard '
    'and shows success feedback',
    (tester) async {
      final clipboard = _Clipboard();
      when(
        () => clipboard.copyPlainText(_multilineUnicodeCode),
      ).thenAnswer((_) async {});
      await tester.pumpWidget(_pump(clipboard));
      await tester.pump();

      await tester.tap(
        find.byKey(const ValueKey('hermes-rich-code-copy-bash')),
      );
      await tester.pump();

      // RED-THEN-GREEN proof (see report): reverting the copy button's
      // onPressed to a no-op makes this verify() call fail with "Actual:
      // never called".
      verify(() => clipboard.copyPlainText(_multilineUnicodeCode)).called(1);
      expect(find.text('Copied to clipboard'), findsOneWidget);
      // Drain the success SnackBar's timer so the test binding doesn't
      // report a pending timer after the widget tree is disposed.
      await tester.pump(const Duration(seconds: 3));
    },
  );

  testWidgets('a clipboard failure does not show the success feedback', (
    tester,
  ) async {
    final clipboard = _Clipboard();
    when(
      () => clipboard.copyPlainText(_multilineUnicodeCode),
    ).thenThrow(StateError('clipboard unavailable'));
    await tester.pumpWidget(_pump(clipboard));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('hermes-rich-code-copy-bash')));
    await tester.pump();

    expect(find.text('Copied to clipboard'), findsNothing);
    expect(find.text('Unknown error'), findsOneWidget);
  });

  testWidgets(
    'default mode scrolls horizontally; a tap wraps the text and a second '
    'tap restores horizontal scroll',
    (tester) async {
      final clipboard = _Clipboard();
      final longLine = 'x' * 400;
      await tester.pumpWidget(_pump(clipboard, code: longLine));
      await tester.pump();

      final codeArea = find.byKey(const ValueKey('hermes-rich-code-bash'));
      final bodyTextFinder = find.byKey(
        const ValueKey('hermes-rich-code-body-bash'),
      );
      Text bodyText() => tester.widget<Text>(bodyTextFinder);

      expect(
        find.descendant(
          of: codeArea,
          matching: find.byType(SingleChildScrollView),
        ),
        findsOneWidget,
      );
      expect(bodyText().softWrap, isFalse);

      // Tap the scroll viewport (correctly sized to the visible container,
      // unlike the unbounded Text it scrolls) so the tap always lands on
      // screen regardless of how wide the unwrapped content is.
      await tester.tap(
        find.descendant(
          of: codeArea,
          matching: find.byType(SingleChildScrollView),
        ),
      );
      await tester.pump();

      expect(
        find.descendant(
          of: codeArea,
          matching: find.byType(SingleChildScrollView),
        ),
        findsNothing,
      );
      expect(bodyText().softWrap, isTrue);

      // Now wrapped: the Text is bounded to the container width, so it's
      // safe to tap directly.
      await tester.tap(bodyTextFinder);
      await tester.pump();

      expect(
        find.descendant(
          of: codeArea,
          matching: find.byType(SingleChildScrollView),
        ),
        findsOneWidget,
      );
      expect(bodyText().softWrap, isFalse);
    },
  );

  testWidgets('the wrap toggle in the header also toggles wrap mode', (
    tester,
  ) async {
    final clipboard = _Clipboard();
    final longLine = 'y' * 400;
    await tester.pumpWidget(_pump(clipboard, code: longLine));
    await tester.pump();

    final codeArea = find.byKey(const ValueKey('hermes-rich-code-bash'));
    expect(
      find.descendant(
        of: codeArea,
        matching: find.byType(SingleChildScrollView),
      ),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey('hermes-rich-code-wrap-bash')));
    await tester.pump();

    expect(
      find.descendant(
        of: codeArea,
        matching: find.byType(SingleChildScrollView),
      ),
      findsNothing,
    );
  });

  testWidgets(
    'the copy button has a Semantics label and a >= 44px touch target',
    (tester) async {
      final clipboard = _Clipboard();
      await tester.pumpWidget(_pump(clipboard));
      await tester.pump();

      final copyButton = find.byKey(
        const ValueKey('hermes-rich-code-copy-bash'),
      );
      expect(tester.getSemantics(copyButton).label, 'Copy');
      final size = tester.getSize(copyButton);
      expect(size.width, greaterThanOrEqualTo(44));
      expect(size.height, greaterThanOrEqualTo(44));
    },
  );

  testWidgets(
    'the wrap toggle has a Semantics label that flips with state and a '
    '>= 44px touch target',
    (tester) async {
      final clipboard = _Clipboard();
      await tester.pumpWidget(_pump(clipboard));
      await tester.pump();

      final wrapButton = find.byKey(
        const ValueKey('hermes-rich-code-wrap-bash'),
      );
      expect(tester.getSemantics(wrapButton).label, 'Expand');
      final size = tester.getSize(wrapButton);
      expect(size.width, greaterThanOrEqualTo(44));
      expect(size.height, greaterThanOrEqualTo(44));

      await tester.tap(wrapButton);
      await tester.pump();
      expect(tester.getSemantics(wrapButton).label, 'Collapse');
    },
  );

  testWidgets('an unlabelled block drops the empty header strip but keeps both '
      'controls in the top-right corner', (tester) async {
    final clipboard = _Clipboard();
    when(() => clipboard.copyPlainText(any())).thenAnswer((_) async {});
    await tester.pumpWidget(_pump(clipboard, language: ''));
    await tester.pump();

    final block = find.byKey(const ValueKey('hermes-rich-code-'));
    final copyButton = find.byKey(const ValueKey('hermes-rich-code-copy-'));
    final wrapButton = find.byKey(const ValueKey('hermes-rich-code-wrap-'));
    expect(copyButton, findsOneWidget);
    expect(wrapButton, findsOneWidget);

    // The 44px header strip and its Divider are exactly what made four
    // consecutive stock commands render as four tall empty bars.
    expect(
      find.descendant(of: block, matching: find.byType(Divider)),
      findsNothing,
    );
    // The code, not a control, is the first thing at the top-left.
    final blockRect = tester.getRect(block);
    final codeRect = tester.getRect(
      find.byKey(const ValueKey('hermes-rich-code-body-')),
    );
    expect(codeRect.top - blockRect.top, lessThan(24));
    final copyRect = tester.getRect(copyButton);
    expect(copyRect.left, greaterThan(codeRect.right - 1));
    expect(tester.getSize(copyButton).height, greaterThanOrEqualTo(44));
    expect(tester.getSize(wrapButton).height, greaterThanOrEqualTo(44));

    // Both still work.
    await tester.tap(wrapButton);
    await tester.pump();
    expect(tester.getSemantics(wrapButton).label, 'Collapse');
    await tester.tap(copyButton);
    await tester.pump();
    verify(() => clipboard.copyPlainText(_multilineUnicodeCode)).called(1);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a labelled block keeps its header row and Divider', (
    tester,
  ) async {
    final clipboard = _Clipboard();
    await tester.pumpWidget(_pump(clipboard, language: 'python'));
    await tester.pump();

    final block = find.byKey(const ValueKey('hermes-rich-code-python'));
    expect(
      find.descendant(of: block, matching: find.byType(Divider)),
      findsOneWidget,
    );
    expect(find.text('PYTHON'), findsOneWidget);
    final codeRect = tester.getRect(
      find.byKey(const ValueKey('hermes-rich-code-body-python')),
    );
    final labelRect = tester.getRect(find.text('PYTHON'));
    expect(labelRect.bottom, lessThanOrEqualTo(codeRect.top));
  });

  testWidgets('two unlabelled blocks keep independent keys and state', (
    tester,
  ) async {
    final clipboard = _Clipboard();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          chatClipboardControllerProvider.overrideWithValue(clipboard),
        ],
        child: const Scaffold(
          body: Column(
            children: [
              TextOnlyCodeBlock(language: '', code: 'first', keySuffix: 'a'),
              TextOnlyCodeBlock(language: '', code: 'second', keySuffix: 'b'),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('hermes-rich-code-a')), findsOneWidget);
    expect(find.byKey(const ValueKey('hermes-rich-code-b')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('hermes-rich-code-wrap-a')));
    await tester.pump();
    expect(
      tester
          .getSemantics(find.byKey(const ValueKey('hermes-rich-code-wrap-a')))
          .label,
      'Collapse',
    );
    expect(
      tester
          .getSemantics(find.byKey(const ValueKey('hermes-rich-code-wrap-b')))
          .label,
      'Expand',
    );
  });

  testWidgets('the container key stays keyed by language', (tester) async {
    final clipboard = _Clipboard();
    await tester.pumpWidget(_pump(clipboard, language: 'Dart'));
    await tester.pump();

    expect(find.byKey(const ValueKey('hermes-rich-code-dart')), findsOneWidget);
  });
}
