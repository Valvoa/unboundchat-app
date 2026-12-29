// SPDX-License-Identifier: MIT
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_rail_switch.dart';

void main() {
  testWidgets('switch exposes state and a 44px target', (tester) async {
    var value = false;
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: Center(
              child: OpenRailSwitch(
                value: value,
                semanticLabel: 'Sync',
                onChanged: (next) => setState(() => value = next),
              ),
            ),
          ),
        ),
      ),
    );
    expect(tester.getSize(find.byType(OpenRailSwitch)), const Size(44, 44));
    expect(
      tester
          .getSemantics(find.byType(OpenRailSwitch))
          .flagsCollection
          .isToggled,
      Tristate.isFalse,
    );
    await tester.tap(find.byType(OpenRailSwitch));
    await tester.pumpAndSettle();
    expect(value, isTrue);
    expect(
      tester
          .getSemantics(find.byType(OpenRailSwitch))
          .flagsCollection
          .isToggled,
      Tristate.isTrue,
    );
  });

  testWidgets('Space toggles and a disabled switch cannot take focus', (
    tester,
  ) async {
    var value = false;
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) => Scaffold(
            body: Column(
              children: [
                OpenRailSwitch(
                  value: value,
                  onChanged: (next) => setState(() => value = next),
                  semanticLabel: 'Sync',
                ),
                const OpenRailSwitch(
                  value: false,
                  onChanged: null,
                  semanticLabel: 'Disabled',
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(value, isTrue);
    final disabled = tester.widget<FocusableActionDetector>(
      find.descendant(
        of: find.byType(OpenRailSwitch).at(1),
        matching: find.byType(FocusableActionDetector),
      ),
    );
    expect(disabled.enabled, isFalse);
  });

  testWidgets('focus ring has a two-pixel gap on every side', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: OpenRailSwitch(
            value: false,
            onChanged: _noop,
            semanticLabel: 'Sync',
          ),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    final switchFinder = find.byType(OpenRailSwitch);
    final ring = find.descendant(
      of: switchFinder,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is DecoratedBox &&
            widget.decoration is BoxDecoration &&
            (widget.decoration as BoxDecoration).border?.top.width == 2,
      ),
    );
    final track = find.descendant(
      of: switchFinder,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is AnimatedContainer && widget.constraints?.maxWidth == 44,
      ),
    );
    expect(ring, findsOneWidget);
    expect(track, findsOneWidget);
    final ringRect = tester.getRect(ring);
    final trackRect = tester.getRect(track);
    expect(trackRect.left - (ringRect.left + 2), 2);
    expect((ringRect.right - 2) - trackRect.right, 2);
    expect(trackRect.top - (ringRect.top + 2), 2);
    expect((ringRect.bottom - 2) - trackRect.bottom, 2);
  });

  testWidgets('on thumb sits at the logical end and motion reduces', (
    tester,
  ) async {
    for (final direction in [TextDirection.ltr, TextDirection.rtl]) {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(disableAnimations: true),
            child: Directionality(
              textDirection: direction,
              child: Scaffold(
                body: OpenRailSwitch(
                  value: true,
                  onChanged: (_) {},
                  semanticLabel: 'Sync',
                ),
              ),
            ),
          ),
        ),
      );
      final thumb = find.descendant(
        of: find.byType(AnimatedPositionedDirectional),
        matching: find.byType(AnimatedContainer),
      );
      final track = find
          .ancestor(
            of: find.byType(AnimatedPositionedDirectional),
            matching: find.byType(AnimatedContainer),
          )
          .first;
      if (direction == TextDirection.ltr) {
        expect(
          tester.getCenter(thumb).dx,
          greaterThan(tester.getCenter(track).dx),
        );
      } else {
        expect(
          tester.getCenter(thumb).dx,
          lessThan(tester.getCenter(track).dx),
        );
      }
      expect(tester.hasRunningAnimations, isFalse);
    }
  });
}

void _noop(bool value) {}
