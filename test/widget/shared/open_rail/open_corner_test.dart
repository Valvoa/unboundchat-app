// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/open_rail_tokens.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_progress.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_rail_switch.dart';
import 'package:unboundchat/shared/widgets/open_rail/rail_indicator.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';

import '../../../helpers/open_rail_golden_harness.dart';

void main() {
  for (final brightness in [Brightness.light, Brightness.dark]) {
    for (final direction in [TextDirection.ltr, TextDirection.rtl]) {
      testWidgets('primitives ${brightness.name} ${direction.name} golden', (
        tester,
      ) async {
        await pumpOpenRailGolden(
          tester,
          brightness: brightness,
          textDirection: direction,
          home: Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: Center(
                child: SizedBox(
                  width: 300,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      OpenCornerBox(
                        background: context.chroma.surface,
                        padding: const EdgeInsets.all(20),
                        child: const SizedBox(
                          width: 260,
                          height: 100,
                          child: Center(child: Text('Open Rail')),
                        ),
                      ),
                      const SizedBox(height: 20),
                      const SizedBox(
                        height: 48,
                        child: Stack(
                          children: [
                            Positioned.fill(
                              child: Center(child: Text('Selected')),
                            ),
                            RailIndicator(active: true),
                          ],
                        ),
                      ),
                      const SizedBox(height: 20),
                      const Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          OpenRailSwitch(
                            value: true,
                            onChanged: null,
                            semanticLabel: 'Enabled',
                          ),
                          PixelProgress(value: .65, cells: 10),
                          PixelHopIndicator(label: 'Thinking'),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile(
            'goldens/open_rail_primitives_${brightness.name}_${direction.name}.png',
          ),
        );
      });
    }
  }

  testWidgets('gap moves to the top end in RTL and grows when hot', (
    tester,
  ) async {
    Widget scene({
      required TextDirection direction,
      required bool hot,
      bool reduce = false,
    }) => MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: reduce),
        child: Directionality(
          textDirection: direction,
          child: Scaffold(
            body: Center(
              child: OpenCornerBox(
                hot: hot,
                pixelColor: Colors.green,
                child: const SizedBox(width: 200, height: 100),
              ),
            ),
          ),
        ),
      ),
    );
    OpenCornerPainter painter() => tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((widget) => widget.foregroundPainter)
        .whereType<OpenCornerPainter>()
        .single;
    await tester.pumpWidget(scene(direction: TextDirection.ltr, hot: false));
    final restingBorder = painter().color;
    expect(painter().gap, AppOpenCorner.gapRest);
    expect(painter().rtl, isFalse);
    await tester.pumpWidget(scene(direction: TextDirection.ltr, hot: true));
    await tester.pump(const Duration(milliseconds: 160));
    expect(painter().gap, greaterThan(AppOpenCorner.gapRest));
    expect(painter().gap, lessThan(AppOpenCorner.gapFocus));
    expect(painter().color, isNot(restingBorder));
    await tester.pump(const Duration(milliseconds: 200));
    expect(painter().gap, AppOpenCorner.gapFocus);
    await tester.pumpWidget(
      scene(direction: TextDirection.rtl, hot: true, reduce: true),
    );
    await tester.pump();
    expect(painter().rtl, isTrue);
    expect(painter().gap, AppOpenCorner.gapFocus);
    final pixelPainter = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((widget) => widget.painter)
        .whereType<OpenCornerPixelsPainter>()
        .single;
    expect(pixelPainter.color, Colors.green);
    expect(pixelPainter.floatEnabled, isFalse);
  });
}
