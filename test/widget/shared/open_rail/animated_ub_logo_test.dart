// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/shared/widgets/open_rail/animated_ub_logo.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';
import 'package:unboundchat/shared/widgets/open_rail/ub_logo_geometry.dart';
import 'package:unboundchat/shared/widgets/open_rail/ub_logo_painter.dart';
import 'package:unboundchat/shared/widgets/unbound_logo.dart';

import '../../../helpers/open_rail_golden_harness.dart';

void main() {
  setUp(() {
    AnimatedUbLogo.debugRandom = math.Random(11);
    AnimatedUbLogo.debugResetIntroductions();
  });

  test('logo geometry matches the shipped SVG', () {
    final svg = File(UnboundLogo.assetPath).readAsStringSync();
    final rail = RegExp(
      r'<path id="bubble-rail" d="([^"]+)"',
    ).firstMatch(svg)!.group(1)!;
    expect(UbLogoGeometry.railPath, rail);
    final rects = RegExp(
      r'<rect\b[^>]*>',
    ).allMatches(svg).map((m) => m.group(0)!).toList();
    expect(rects, hasLength(24));
    double attribute(String tag, String name) =>
        double.parse(RegExp('$name="([^"]+)"').firstMatch(tag)!.group(1)!);
    for (var i = 0; i < rects.length; i++) {
      final actual = UbLogoGeometry.pixels[i];
      expect(actual.x, attribute(rects[i], 'x'));
      expect(actual.y, attribute(rects[i], 'y'));
      expect(actual.width, attribute(rects[i], 'width'));
      expect(actual.height, attribute(rects[i], 'height'));
      expect(actual.radius, attribute(rects[i], 'rx'));
      expect(
        actual.kind,
        i < 19
            ? 'cyan'
            : i < 23
            ? 'blue'
            : 'spark',
      );
    }
  });

  test('painter rail follows the shipped SVG path', () {
    final svg = File(UnboundLogo.assetPath).readAsStringSync();
    final source = RegExp(
      r'<path id="bubble-rail" d="([^"]+)"',
    ).firstMatch(svg)!.group(1)!;
    final tokens = RegExp(
      r'[MHVLC]|-?\d+(?:\.\d+)?',
    ).allMatches(source).map((match) => match.group(0)!).toList();
    final path = Path();
    var i = 0;
    var x = 0.0;
    var y = 0.0;
    double number() => double.parse(tokens[i++]);
    while (i < tokens.length) {
      switch (tokens[i++]) {
        case 'M':
          x = number();
          y = number();
          path.moveTo(x, y);
        case 'H':
          x = number();
          path.lineTo(x, y);
        case 'V':
          y = number();
          path.lineTo(x, y);
        case 'L':
          x = number();
          y = number();
          path.lineTo(x, y);
        case 'C':
          final x1 = number();
          final y1 = number();
          final x2 = number();
          final y2 = number();
          x = number();
          y = number();
          path.cubicTo(x1, y1, x2, y2, x, y);
      }
    }
    final expected = path.computeMetrics().single;
    final actual = UbLogoPainter.debugRailPath.computeMetrics().single;
    expect(actual.length, closeTo(expected.length, .001));
    for (var fraction = 0.0; fraction <= 1; fraction += .05) {
      final a = actual.getTangentForOffset(actual.length * fraction)!.position;
      final b = expected
          .getTangentForOffset(expected.length * fraction)!
          .position;
      expect((a - b).distance, lessThan(.001));
    }
  });

  for (final dimension in [48.0, 300.0]) {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final tone = brightness.name;
      testWidgets('rest $dimension $tone matches shipped SVG pixels', (
        tester,
      ) async {
        final original = await _capture(tester, dimension, brightness, false);
        final animated = await _capture(tester, dimension, brightness, true);
        expect(original.length, animated.length);
        var changed = 0;
        final pixels = original.length ~/ 4;
        for (var i = 0; i < original.length; i += 4) {
          if (List.generate(
            4,
            (channel) => (original[i + channel] - animated[i + channel]).abs(),
          ).any((delta) => delta > 8)) {
            changed++;
          }
        }
        final ratio = changed / pixels;
        // Reported in the test log for the F1 visual handover.
        // ignore: avoid_print
        print(
          'AnimatedUbLogo pixel diff $dimension $tone: $changed/$pixels = ${(ratio * 100).toStringAsFixed(4)}%',
        );
        expect(ratio, lessThan(.01));
      });

      testWidgets('rest $dimension $tone golden', (tester) async {
        final key = GlobalKey();
        await pumpOpenRailGolden(
          tester,
          home: Scaffold(
            body: Center(
              child: RepaintBoundary(
                key: key,
                child: ColoredBox(
                  color: AppChroma.from(
                    brightness: brightness,
                    seed: AccentPresets.defaultSeed,
                  ).canvas,
                  child: SizedBox.square(
                    dimension: dimension * 1.5,
                    child: Center(child: _restPainter(dimension)),
                  ),
                ),
              ),
            ),
          ),
          brightness: brightness,
        );
        await expectLater(
          find.byKey(key),
          matchesGoldenFile(
            'goldens/animated_ub_logo_rest_${dimension.toInt()}_$tone.png',
          ),
        );
      });
    }
  }

  testWidgets('reduced motion paints final intro frame without a ticker', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: AnimatedUbLogo(dimension: 48, intro: true, alive: true),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.hasRunningAnimations, isFalse);
    expect(find.byType(UnboundLogo), findsOneWidget);
  });

  testWidgets('120 Hz alive frames repaint without rebuilding the artwork', (
    tester,
  ) async {
    AppMotionFx.debugAmbientLoopsEnabled = true;
    addTearDown(() => AppMotionFx.debugAmbientLoopsEnabled = false);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: PixelFxHost(
            child: Center(child: AnimatedUbLogo(dimension: 300, alive: true)),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    final paint = find.descendant(
      of: find.byType(AnimatedUbLogo),
      matching: find.byType(CustomPaint),
    );
    final artwork = tester.widget<CustomPaint>(paint);
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.descendant(
        of: find.byType(AnimatedUbLogo),
        matching: find.byType(RepaintBoundary),
      ),
    );
    boundary.debugResetMetrics();
    for (var frame = 0; frame < 120; frame++) {
      await tester.pump(const Duration(microseconds: 8333));
      expect(tester.widget<CustomPaint>(paint), same(artwork));
    }
    expect(boundary.debugAsymmetricPaintCount, 120);
    expect(boundary.debugSymmetricPaintCount, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('tap, double tap, and 600ms hold emit the right actions', (
    tester,
  ) async {
    final events = <UbLogoEvent>[];
    final subscription = AnimatedUbLogo.events.listen(events.add);
    addTearDown(subscription.cancel);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Center(
            child: AnimatedUbLogo(
              dimension: 100,
              interactive: true,
              semanticLabel: 'Logo',
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(AnimatedUbLogo));
    await tester.pump(const Duration(milliseconds: 350));
    expect(events.last.kind, UbLogoEventKind.hop);
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.byType(AnimatedUbLogo));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.byType(AnimatedUbLogo));
    await tester.pump();
    expect(events.last.kind, UbLogoEventKind.replay);
    await tester.pump(const Duration(seconds: 3));
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(AnimatedUbLogo)),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(
      events.where((event) => event.kind == UbLogoEventKind.scatter),
      isEmpty,
    );
    await tester.pump(const Duration(milliseconds: 101));
    expect(events.last.kind, UbLogoEventKind.scatter);
    await gesture.up();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('reduced motion still emits logo actions without particles', (
    tester,
  ) async {
    final events = <UbLogoEvent>[];
    final subscription = AnimatedUbLogo.events.listen(events.add);
    addTearDown(subscription.cancel);
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: Scaffold(
            body: AnimatedUbLogo(
              dimension: 100,
              interactive: true,
              semanticLabel: 'Logo',
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(AnimatedUbLogo));
    await tester.pump(const Duration(milliseconds: 350));
    expect(events.last.kind, UbLogoEventKind.hop);
    await tester.tap(find.byType(AnimatedUbLogo));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.byType(AnimatedUbLogo));
    await tester.pump();
    expect(events.last.kind, UbLogoEventKind.replay);
    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(AnimatedUbLogo)),
    );
    await tester.pump(const Duration(milliseconds: 601));
    expect(events.last.kind, UbLogoEventKind.scatter);
    await gesture.up();
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('logo has one image label', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: AnimatedUbLogo(dimension: 48))),
    );
    expect(find.bySemanticsLabel('UnboundChat'), findsNothing);
  });

  testWidgets('small interactive logo keeps a 44px hit target', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: AnimatedUbLogo(
            dimension: 32,
            interactive: true,
            semanticLabel: 'Logo',
          ),
        ),
      ),
    );
    expect(tester.getSize(find.byType(AnimatedUbLogo)), const Size(44, 44));
    expect(find.bySemanticsLabel('Logo'), findsOneWidget);
  });
}

Future<List<int>> _capture(
  WidgetTester tester,
  double dimension,
  Brightness brightness,
  bool animated,
) async {
  final key = GlobalKey();
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(brightness: brightness),
      home: Scaffold(
        body: Center(
          child: RepaintBoundary(
            key: key,
            child: ColoredBox(
              color: AppChroma.from(
                brightness: brightness,
                seed: AccentPresets.defaultSeed,
              ).canvas,
              child: SizedBox.square(
                dimension: dimension * 1.5,
                child: Center(
                  child: animated
                      ? _restPainter(dimension)
                      : UnboundLogo(dimension: dimension),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  return (await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      return data!.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }))!;
}

Widget _restPainter(double dimension) => SizedBox.square(
  dimension: dimension,
  child: OverflowBox(
    minWidth: dimension * UnboundLogo.opticalScale,
    maxWidth: dimension * UnboundLogo.opticalScale,
    minHeight: dimension * UnboundLogo.opticalScale,
    maxHeight: dimension * UnboundLogo.opticalScale,
    child: CustomPaint(
      size: Size.square(dimension * UnboundLogo.opticalScale),
      painter: const UbLogoPainter(
        draw: 1,
        pop: 1,
        float: 0,
        floatAmount: 0,
        hop: 0,
        scatter: 0,
        scatterOffsets: [],
        scatterRotations: [],
      ),
    ),
  ),
);
