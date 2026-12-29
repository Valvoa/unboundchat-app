// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/shared/widgets/open_rail/sync_dot.dart';

void main() {
  testWidgets('sync dot breathes from full to 35% and back smoothly', (
    tester,
  ) async {
    AppMotionFx.debugAmbientLoopsEnabled = true;
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SyncDot())));
    double opacity() => tester
        .widget<Opacity>(
          find.descendant(
            of: find.byType(SyncDot),
            matching: find.byType(Opacity),
          ),
        )
        .opacity;
    expect(opacity(), closeTo(1, .01));
    await tester.pump(const Duration(milliseconds: 1200));
    expect(opacity(), closeTo(.35, .03));
    await tester.pump(const Duration(milliseconds: 1200));
    expect(opacity(), closeTo(1, .03));
  });
}
