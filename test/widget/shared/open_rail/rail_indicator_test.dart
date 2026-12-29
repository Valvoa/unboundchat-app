// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/open_rail/rail_indicator.dart';

void main() {
  Widget scene({
    required bool active,
    required TextDirection direction,
    bool reduce = false,
  }) => MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(disableAnimations: reduce),
      child: Directionality(
        textDirection: direction,
        child: Scaffold(
          body: Center(
            child: SizedBox(
              width: 200,
              height: 48,
              child: Stack(
                children: [
                  const Positioned.fill(child: Text('Selected')),
                  RailIndicator(active: active, spark: true),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('rail uses the start edge in each direction', (tester) async {
    await tester.pumpWidget(
      scene(active: true, direction: TextDirection.ltr, reduce: true),
    );
    final rail = find.descendant(
      of: find.byType(RailIndicator),
      matching: find.byType(DecoratedBox),
    );
    expect(tester.getRect(rail).left, 300);
    await tester.pumpWidget(
      scene(active: true, direction: TextDirection.rtl, reduce: true),
    );
    expect(tester.getRect(rail).right, 500);
    expect(find.byKey(const ValueKey('openRailRailSpark')), findsNothing);
  });

  testWidgets('spark runs once on activation and is skipped when reduced', (
    tester,
  ) async {
    await tester.pumpWidget(scene(active: false, direction: TextDirection.ltr));
    await tester.pumpWidget(scene(active: true, direction: TextDirection.ltr));
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.byKey(const ValueKey('openRailRailSpark')), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(const ValueKey('openRailRailSpark')), findsNothing);
    await tester.pumpWidget(scene(active: true, direction: TextDirection.ltr));
    expect(find.byKey(const ValueKey('openRailRailSpark')), findsNothing);
    await tester.pumpWidget(scene(active: false, direction: TextDirection.ltr));
    await tester.pumpWidget(
      scene(active: true, direction: TextDirection.ltr, reduce: true),
    );
    expect(find.byKey(const ValueKey('openRailRailSpark')), findsNothing);
  });
}
