// SPDX-License-Identifier: MIT
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/open_rail_tokens.dart';
import 'package:unboundchat/core/config/platform_ui.dart';

void main() {
  test('composite gradients use the active theme and accent', () {
    final amber = AccentPresets.all
        .firstWhere((p) => p.name.toLowerCase().contains('amber'))
        .color;
    const navy = AccentPresets.defaultSeed;
    final lightAmber = AppChroma.from(
      brightness: Brightness.light,
      seed: amber,
    );
    final darkAmber = AppChroma.from(brightness: Brightness.dark, seed: amber);
    final lightNavy = AppChroma.from(brightness: Brightness.light, seed: navy);
    expect(lightAmber.accentGradient.colors, [
      lightAmber.accentHover,
      lightAmber.accent,
    ]);
    expect(lightAmber.bubbleGradient.colors, [
      lightAmber.bubbleTop,
      lightAmber.bubbleBottom,
    ]);
    expect(
      lightAmber.accentGradient.colors.last,
      isNot(lightNavy.accentGradient.colors.last),
    );
    expect(
      lightAmber.bubbleGradient.colors,
      isNot(darkAmber.bubbleGradient.colors),
    );
    expect(
      lightAmber.bubbleGradient.colors.every(
        (color) => HSLColor.fromColor(color).lightness >= .9,
      ),
      isTrue,
    );
    expect(lightAmber.dangerGradient.colors.last, lightAmber.danger);
  });

  test('tile hue 262 resolves to the approved OKLCH sRGB swatch', () {
    final tile = AppTileHue.resolve(262);
    expect((tile.fg.r * 255).round(), closeTo(107, 2));
    expect((tile.fg.g * 255).round(), closeTo(151, 2));
    expect((tile.fg.b * 255).round(), closeTo(232, 2));
    expect(tile.bg.a, closeTo(AppTileHue.bgAlpha, .005));
    expect(tile.border.a, closeTo(AppTileHue.borderAlpha, .005));
    expect(AppTileHue.snapToFolderHue(359), 0);
  });

  test('pixel radii follow square size', () {
    expect(AppPixel.radiusFor(5), 1);
    expect(AppPixel.radiusFor(6), 2);
    expect(AppPixel.radiusFor(10), 2);
    expect(AppPixel.radiusFor(14), 3);
  });

  test('atmosphere midpoint blends accent over canvas first', () async {
    final chroma = AppChroma.from(
      brightness: Brightness.light,
      seed: AccentPresets.defaultSeed,
    );
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    const rect = Rect.fromLTWH(0, 0, 100, 100);
    canvas.drawRect(
      rect,
      Paint()..shader = AppAtmosphere.shader(chroma, Brightness.light, rect),
    );
    final image = await recorder.endRecording().toImage(100, 100);
    final bytes = (await image.toByteData(
      format: ui.ImageByteFormat.rawRgba,
    ))!.buffer.asUint8List();
    image.dispose();
    const center = Offset(82, -6);
    final radius = (rect.bottomLeft - center).distance;
    final t =
        (const Offset(82.5, 29.5) - center).distance /
        (radius * AppAtmosphere.chromeStop);
    double channel(double accent, double base, double chrome) =>
        (accent * AppAtmosphere.alphaLight +
                base * (1 - AppAtmosphere.alphaLight)) *
            (1 - t) +
        chrome * t;
    final expected = [
      channel(chroma.accent.r, chroma.canvas.r, chroma.chrome.r),
      channel(chroma.accent.g, chroma.canvas.g, chroma.chrome.g),
      channel(chroma.accent.b, chroma.canvas.b, chroma.chrome.b),
    ];
    const offset = (29 * 100 + 82) * 4;
    for (var i = 0; i < 3; i++) {
      expect(bytes[offset + i], closeTo((expected[i] * 255).round(), 3));
    }
  });

  test('shortcut hints use the platform modifier', () {
    addTearDown(() => PlatformUI.debugIsMacOSOverride = null);
    PlatformUI.debugIsMacOSOverride = true;
    expect(PlatformUI.shortcutModifierLabel, '⌘');
    PlatformUI.debugIsMacOSOverride = false;
    expect(PlatformUI.shortcutModifierLabel, 'Ctrl');
  });

  for (final form in <(Size, bool, AppLayoutClass, bool)>[
    (const Size(412, 892), false, AppLayoutClass.phone, false),
    (const Size(884, 1104), false, AppLayoutClass.splitTouch, false),
    (const Size(820, 1180), false, AppLayoutClass.splitTouch, false),
    (const Size(720, 900), true, AppLayoutClass.desktop, true),
  ]) {
    testWidgets('layout class for ${form.$1} desktop=${form.$2}', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = form.$2;
      addTearDown(() {
        PlatformUI.debugIsDesktopOverride = null;
        AppLayoutClass.debugOverride = null;
      });
      tester.view.physicalSize = form.$1;
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      late AppLayoutClass actual;
      late bool collapsed;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              actual = AppLayoutClass.of(context);
              collapsed = AppLayoutClass.sidebarAutoCollapsed(context);
              return const SizedBox();
            },
          ),
        ),
      );
      expect(actual, form.$3);
      expect(collapsed, form.$4);
    });
  }
}
