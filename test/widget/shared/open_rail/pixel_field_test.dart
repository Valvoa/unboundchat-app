// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/shared/widgets/open_rail/animated_ub_logo.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_field.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';
import 'package:unboundchat/shared/widgets/open_rail/sync_dot.dart';

void main() {
  testWidgets('ambient decoration settles with the test switch off', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              SizedBox(height: 80, child: PixelField(seed: 3)),
              OpenCornerBox(child: SizedBox(width: 100, height: 80)),
              AnimatedUbLogo(dimension: 48, alive: true),
              SyncDot(),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('reduced motion paints a stable seeded field', (tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.buildLight(),
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: Center(
                child: RepaintBoundary(
                  key: key,
                  child: ColoredBox(
                    color: context.chroma.canvas,
                    child: const SizedBox(
                      width: 320,
                      height: 320,
                      child: PixelField(seed: 19),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.hasRunningAnimations, isFalse);
    await expectLater(
      find.byKey(key),
      matchesGoldenFile('goldens/pixel_field_rest_light.png'),
    );
  });

  testWidgets('TickerMode pauses the ambient field', (tester) async {
    final previous = AppMotionFx.debugAmbientLoopsEnabled;
    AppMotionFx.debugAmbientLoopsEnabled = true;
    addTearDown(() => AppMotionFx.debugAmbientLoopsEnabled = previous);
    await tester.pumpWidget(
      const MaterialApp(
        home: PixelFxHost(child: Scaffold(body: PixelField(seed: 3))),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.hasRunningAnimations, isTrue);
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: false),
          child: Scaffold(
            body: PixelFxHost(
              child: TickerMode(enabled: false, child: PixelField(seed: 3)),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.hasRunningAnimations, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unchanged field does not repaint on parent rebuild', (
    tester,
  ) async {
    AppMotionFx.debugAmbientLoopsEnabled = false;
    addTearDown(() => AppMotionFx.debugAmbientLoopsEnabled = true);
    late StateSetter rebuild;
    final key = GlobalKey<PixelFieldState>();
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return Scaffold(body: PixelField(key: key, seed: 3));
          },
        ),
      ),
    );
    final paintFinder = find.descendant(
      of: find.byType(PixelField),
      matching: find.byType(CustomPaint),
    );
    final oldPainter = tester.widget<CustomPaint>(paintFinder).painter!;
    final oldState = key.currentState;
    rebuild(() {});
    await tester.pump();
    expect(key.currentState, same(oldState));
    final newPainter = tester.widget<CustomPaint>(paintFinder).painter!;
    expect(identical(newPainter, oldPainter), isFalse);
    expect(newPainter.shouldRepaint(oldPainter), isFalse);
  });

  testWidgets('field under content sees hover and ages at 120 Hz', (
    tester,
  ) async {
    final previous = AppMotionFx.debugAmbientLoopsEnabled;
    AppMotionFx.debugAmbientLoopsEnabled = true;
    addTearDown(() => AppMotionFx.debugAmbientLoopsEnabled = previous);
    final key = GlobalKey<PixelFieldState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PixelFxHost(
            child: PixelField(
              key: key,
              seed: 3,
              child: const ColoredBox(
                color: Colors.transparent,
                child: SizedBox.expand(),
              ),
            ),
          ),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.moveTo(const Offset(700, 300));
    await tester.pump(const Duration(microseconds: 8333));
    final firstAge = key.currentState!.debugFirstLife;
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(microseconds: 8333));
    }
    expect(key.currentState!.debugParallax.dx, greaterThan(0));
    expect(key.currentState!.debugFirstLife, greaterThan(firstAge + 2));
    await mouse.removePointer();
  });

  testWidgets('60 animated frames repaint only the field, within its draws', (
    tester,
  ) async {
    final previous = AppMotionFx.debugAmbientLoopsEnabled;
    AppMotionFx.debugAmbientLoopsEnabled = true;
    addTearDown(() => AppMotionFx.debugAmbientLoopsEnabled = previous);
    const count = 120;
    await tester.pumpWidget(
      const MaterialApp(
        home: PixelFxHost(
          child: Scaffold(body: PixelField(seed: 17, count: count)),
        ),
      ),
    );
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    final paintFinder = find.descendant(
      of: find.byType(PixelField),
      matching: find.byType(CustomPaint),
    );
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.descendant(
        of: find.byType(PixelField),
        matching: find.byType(RepaintBoundary),
      ),
    );
    final widget = tester.widget<CustomPaint>(paintFinder);
    boundary.debugResetMetrics();
    for (var frame = 0; frame < 60; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    // A host wall clock measured runner load, not the field: the same 60
    // frames took 0.98 ms each alone and 2.23 ms on a loaded gate (7iio). The
    // device budget (≤ 1 ms per frame, 07-qa-checklist) rests on the work per
    // frame, which these assertions pin on any machine.
    // Each frame repaints the field's own layer once, never with an ancestor.
    expect(boundary.debugAsymmetricPaintCount, 60);
    expect(boundary.debugSymmetricPaintCount, 0);
    // Ticks repaint through the painter's listenable and never rebuild.
    expect(tester.widget<CustomPaint>(paintFinder), same(widget));
    // A paint is at most one rounded rect per pixel, with no layers or paths.
    final canvas = TestRecordingCanvas();
    tester
        .renderObject<RenderCustomPaint>(paintFinder)
        .paint(TestRecordingPaintingContext(canvas), Offset.zero);
    final calls = [
      for (final call in canvas.invocations) call.invocation.memberName,
    ];
    expect(
      calls.where((name) => name == #drawRRect).length,
      inInclusiveRange(1, count),
    );
    expect(
      calls.toSet().difference({#drawRRect, #save, #restore, #translate}),
      isEmpty,
    );
  });

  testWidgets('120 simultaneous overlay particles paint and expire', (
    tester,
  ) async {
    late BuildContext effectContext;
    final host = GlobalKey<PixelFxHostState>();
    await tester.pumpWidget(
      MaterialApp(
        home: PixelFxHost(
          key: host,
          child: Scaffold(
            body: Builder(
              builder: (context) {
                effectContext = context;
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      ),
    );
    PixelFx.burst(
      effectContext,
      const Offset(400, 300),
      const PixelBurst(n: 120),
    );
    await tester.pump(const Duration(milliseconds: 16));
    expect(host.currentState!.debugParticleCount, 120);
    for (var frame = 0; frame < 60; frame++) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.takeException(), isNull);
    }
    expect(host.currentState!.debugParticleCount, 0);
  });
}
