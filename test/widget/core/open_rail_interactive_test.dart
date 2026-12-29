// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/open_rail_tokens.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/shared/widgets/open_rail/rail_indicator.dart';

void main() {
  testWidgets('row rail uses the logical start edge in RTL', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: const Directionality(
          textDirection: TextDirection.rtl,
          child: Scaffold(
            body: Interactive(
              style: InteractiveStyle.row,
              active: true,
              child: SizedBox(width: 220, height: 48, child: Text('Selected')),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final rail = tester.getRect(find.byType(RailIndicator));
    final row = tester.getRect(find.byType(Interactive));
    expect(rail.right, closeTo(row.right, .1));
  });

  testWidgets('pill shrinks to its press token and focus gains a ring', (
    tester,
  ) async {
    var pressed = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(
          body: Center(
            child: Interactive(
              style: InteractiveStyle.pill,
              semanticLabel: 'Filter',
              onTap: _noop,
              builder: (context, state, _) {
                pressed = state.pressed;
                return const Text('Filter');
              },
            ),
          ),
        ),
      ),
    );
    final center = tester.getCenter(find.byType(Interactive));
    final gesture = await tester.startGesture(center);
    await tester.pump(const Duration(milliseconds: 100));
    expect(pressed, isTrue);
    await tester.pump(const Duration(milliseconds: 240));
    final scales = tester
        .widgetList<Transform>(
          find.descendant(
            of: find.byType(Interactive),
            matching: find.byType(Transform),
          ),
        )
        .map((widget) => widget.transform.entry(0, 0));
    expect(scales, contains(closeTo(AppPressScale.pill, .002)));
    await gesture.up();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    final decoration =
        tester
                .widgetList<AnimatedContainer>(
                  find.descendant(
                    of: find.byType(Interactive),
                    matching: find.byType(AnimatedContainer),
                  ),
                )
                .first
                .decoration!
            as BoxDecoration;
    expect(
      decoration.boxShadow,
      contains(
        isA<BoxShadow>().having(
          (shadow) => shadow.color,
          'color',
          AppTheme.light.extension<AppChroma>()!.accentBorder,
        ),
      ),
    );
    expect(
      decoration.boxShadow,
      contains(
        isA<BoxShadow>().having((shadow) => shadow.spreadRadius, 'gap', 1),
      ),
    );
  });

  testWidgets('touch-focused search has no extra keyboard ring', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        home: const Scaffold(
          body: Interactive(
            style: InteractiveStyle.search,
            focused: true,
            child: Text('Search'),
          ),
        ),
      ),
    );
    final decoration =
        tester
                .widgetList<AnimatedContainer>(
                  find.descendant(
                    of: find.byType(Interactive),
                    matching: find.byType(AnimatedContainer),
                  ),
                )
                .first
                .decoration
            as BoxDecoration;
    expect(decoration.boxShadow ?? const [], isEmpty);
  });
}

void _noop() {}
