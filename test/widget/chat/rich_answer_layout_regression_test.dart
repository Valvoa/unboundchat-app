// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';

import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    for (final family in ['Main', 'Math', 'Size1']) {
      final loader = FontLoader('packages/flutter_math_fork/KaTeX_$family');
      final variant = family == 'Math' ? 'Italic' : 'Regular';
      loader.addFont(
        rootBundle.load(
          'packages/flutter_math_fork/lib/katex_fonts/fonts/KaTeX_$family-$variant.ttf',
        ),
      );
      await loader.load();
    }
  });
  const equation =
      r'\[3^{200} = \left(3^{2}\right)^{100} = 9^{100}, '
      r'\qquad 2^{300} = \left(2^{3}\right)^{100} = 8^{100}\]';
  for (final dark in [false, true]) {
    testWidgets('U18 full equation is reachable at 1.3 scale, dark=$dark', (
      tester,
    ) async {
      await initTestPreferences();
      await tester.binding.setSurfaceSize(const Size(320, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          theme: dark ? AppTheme.dark : AppTheme.light,
          child: Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: MediaQuery(
                data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
                child: TextBubble(
                  message: buildTestMessage(content: equation),
                  isUser: false,
                  selectionOwnedByAncestor: true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final horizontal = find.byWidgetPredicate(
        (widget) =>
            widget is Scrollable && widget.axisDirection == AxisDirection.right,
      );
      expect(horizontal, findsOneWidget);
      final state = tester.state<ScrollableState>(horizontal);
      expect(state.position.maxScrollExtent, greaterThan(0));
      await tester.drag(horizontal, const Offset(-2000, 0));
      await tester.pumpAndSettle();
      expect(state.position.pixels, closeTo(state.position.maxScrollExtent, 1));
      final math = find.byWidgetPredicate(
        (widget) => widget.runtimeType.toString() == 'Math',
      );
      expect(
        tester.getRect(math).right,
        lessThanOrEqualTo(tester.getRect(horizontal).right + 1),
      );
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=chat.math_layout.degraded'),
            contains('phase=horizontal_scroll'),
            contains('reachable=true'),
            contains('errorCode=chat_preview_invalid'),
            contains('errorRuntimeType=StateError'),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byType(Scaffold),
        matchesGoldenFile(
          'goldens/rich_answer_math_end_${dark ? 'dark' : 'light'}_mobile.png',
        ),
      );
    });
  }
}
