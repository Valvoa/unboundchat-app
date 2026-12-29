// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';

void main() {
  testWidgets('ambient motion switch rests the waiting pixels', (tester) async {
    AppMotionFx.debugAmbientLoopsEnabled = false;
    addTearDown(() => AppMotionFx.debugAmbientLoopsEnabled = true);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: PixelHopIndicator(label: 'Waiting')),
      ),
    );
    await tester.pump();
    expect(find.text('Waiting'), findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
  });
  testWidgets('reduced motion keeps the waiting mark and label still', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: Scaffold(body: PixelHopIndicator(label: 'Thinking')),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Thinking'), findsOneWidget);
    expect(find.bySemanticsLabel('Thinking'), findsWidgets);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('waiting pixels start on the right in RTL', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: Directionality(
            textDirection: TextDirection.rtl,
            child: Scaffold(body: PixelHopIndicator()),
          ),
        ),
      ),
    );
    final pixels = find.byType(PositionedDirectional);
    expect(
      tester.getCenter(pixels.first).dx,
      greaterThan(tester.getCenter(pixels.last).dx),
    );
  });
}
