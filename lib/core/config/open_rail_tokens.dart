// SPDX-License-Identifier: MIT
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'app_chroma.dart';

/// Dimensions and opacity of the three pixels at an open corner.
abstract final class AppOpenCorner {
  AppOpenCorner._();

  /// Border opening at rest.
  static const double gapRest = 22;

  /// Wider border opening while focused or pending.
  static const double gapFocus = 30;

  /// Corner radius of the three loose squares.
  static const double pixelRadius = 1;

  /// Resting opacity of the first two squares.
  static const double pixelOpacityRest = .7;

  /// Resting opacity of the smallest square.
  static const double pixelOpacityRestSmall = .5;

  /// Opacity while the surface is active.
  static const double pixelOpacityHot = 1;

  /// Maximum drift of each loose square.
  static const Offset floatAmplitude = Offset(3, -3);

  /// Start offsets for the three square loops.
  static const List<Duration> floatPhases = [
    Duration.zero,
    Duration(milliseconds: -1600),
    Duration(milliseconds: -3200),
  ];
}

/// Sizes and corners used by square pixel motifs.
abstract final class AppPixel {
  AppPixel._();

  /// Corner radius for squares up to five pixels.
  static const double radiusSmall = 1;

  /// Corner radius for squares from six to ten pixels.
  static const double radiusMedium = 2;

  /// Corner radius for the larger PIN squares.
  static const double radiusPin = 3;

  /// Pick the square corner radius from its rendered side length.
  static double radiusFor(double size) => size <= 5
      ? radiusSmall
      : size <= 10
      ? radiusMedium
      : radiusPin;

  /// Smallest burst square side.
  static const double burstMin = 2;

  /// Largest burst square side.
  static const double burstMax = 5;

  /// Smallest trail square side.
  static const double trailMin = 2;

  /// Largest trail square side.
  static const double trailMax = 6;

  /// Smallest rain square side.
  static const double rainMin = 3;

  /// Largest rain square side.
  static const double rainMax = 8;
}

/// Selected-row rail dimensions.
abstract final class AppRail {
  AppRail._();

  /// Width of a selected-row rail.
  static const double width = 3;

  /// Top and bottom inset of a normal row rail.
  static const double inset = 8;

  /// Inset of a filter-row rail.
  static const double filterInset = 6;

  /// Side length of the departing rail spark.
  static const double sparkSize = 3;

  /// Spark start measured from the row top.
  static const double sparkStartTop = 4;

  /// Spark travel from the rail top, mirrored in RTL.
  static const Offset sparkTravel = Offset(12, -10);
}

/// Press scales for each interactive surface.
abstract final class AppPressScale {
  AppPressScale._();

  /// Pressed scale of a icon button.
  static const double icon = .92;

  /// Pressed scale of a composer tool.
  static const double tool = .92;

  /// Pressed scale of a send button.
  static const double send = .95;

  /// Pressed scale of a primary call to action.
  static const double cta = .985;

  /// Pressed scale of a new chat control.
  static const double newChat = .99;

  /// Pressed scale of a message action.
  static const double action = .94;

  /// Pressed scale of a dialog action.
  static const double dialogButton = .97;

  /// Pressed scale of a PIN keypad key.
  static const double pinKey = .90;

  /// Pressed scale of a selectable row.
  static const double row = .99;

  /// Pressed scale of a compact pill.
  static const double pill = .96;

  /// Pressed scale of a segmented choice.
  static const double segmented = .96;

  /// Pressed scale of a filter control.
  static const double filter = .98;

  /// Pressed scale of a menu item.
  static const double menuItem = .98;
}

/// Block cursor in a streaming reply.
abstract final class AppCursor {
  AppCursor._();

  /// Width of the streaming block cursor.
  static const double width = 8;

  /// Height of the streaming block cursor.
  static const double height = 16;

  /// Corner radius of the streaming block cursor.
  static const double radius = 1;

  /// Opacity during the dim half of its blink.
  static const double dimOpacity = .35;
}

/// Atmospheric background stops.
abstract final class AppAtmosphere {
  AppAtmosphere._();

  /// Accent strength at the center in dark mode.
  static const double alphaDark = .09;

  /// Accent strength at the center in light mode.
  static const double alphaLight = .055;

  /// Horizontal source position as a fraction of the page.
  static const double centerX = .82;

  /// Vertical source position as a fraction of the page.
  static const double centerY = -.06;

  /// Radial stop where atmosphere reaches chrome.
  static const double chromeStop = .52;

  /// Chrome tint strength behind atmospheric headers.
  static const double headerTintOpacity = .72;

  /// Gradient shader extending from the accent source to the farthest corner.
  static Shader shader(AppChroma c, Brightness brightness, Rect rect) {
    final center = Offset(
      rect.left + rect.width * centerX,
      rect.top + rect.height * centerY,
    );
    final radius = [
      rect.topLeft,
      rect.topRight,
      rect.bottomLeft,
      rect.bottomRight,
    ].map((corner) => (corner - center).distance).reduce(math.max);
    return ui.Gradient.radial(
      center,
      radius,
      [
        Color.alphaBlend(
          c.accent.withValues(
            alpha: brightness == Brightness.dark ? alphaDark : alphaLight,
          ),
          c.canvas,
        ),
        c.chrome,
        c.canvas,
      ],
      [0, chromeStop, 1],
    );
  }
}

/// Atmospheric pixel-field bounds and parallax.
abstract final class AppPixelField {
  AppPixelField._();

  /// Usual number of ambient squares.
  static const int count = 34;

  /// Quieter square count for an empty chat.
  static const int countEmptyChat = 22;

  /// Smallest ordinary ambient square.
  static const double minSize = 2;

  /// Largest ordinary ambient square.
  static const double maxSize = 6;

  /// Smallest occasional large square.
  static const double bigMin = 7;

  /// Largest occasional large square.
  static const double bigMax = 11;

  /// Chance that a seeded square uses the large range.
  static const double bigChance = .08;

  /// Maximum pointer offset per unit depth.
  static const double parallax = 7;

  /// Fraction of pointer distance covered each frame.
  static const double parallaxEase = .04;

  /// Maximum frames between accent colour refreshes.
  static const int colorRefreshFrames = 40;
}

/// Foreground and translucent tile colours derived from one hue.
@immutable
class TileHueColors {
  const TileHueColors(this.fg, this.bg, this.border);

  /// The icon colour.
  final Color fg;

  /// The tile fill.
  final Color bg;

  /// The tile outline.
  final Color border;
}

/// Stable OKLCH colour family for conversation and folder tiles.
abstract final class AppTileHue {
  AppTileHue._();

  /// OKLCH lightness for tile icons.
  static const double lightness = .68;

  /// OKLCH colour strength for tile icons.
  static const double chroma = .13;

  /// Icon hue opacity in the tile background.
  static const double bgAlpha = .14;

  /// Icon hue opacity on the tile border.
  static const double borderAlpha = .30;

  /// Ordered hue choices available for folders.
  static const List<double> folderHues = [262, 150, 30, 0, 320, 200, 60, 110];

  /// Stored conversation hue tokens mapped to degrees.
  static const Map<String, double> hueTokenHues = {
    'navy': 262,
    'teal': 170,
    'cyan': 200,
    'amber': 60,
    'rose': 350,
    'violet': 300,
    'green': 150,
  };

  /// Convert the hue to sRGB, reducing chroma only when outside the gamut.
  static TileHueColors resolve(double hue) {
    final angle = hue * math.pi / 180;
    var low = 0.0;
    var high = chroma;
    var channels = _channels(angle, high);
    if (channels.any((channel) => channel < 0 || channel > 1)) {
      for (var i = 0; i < 24; i++) {
        final mid = (low + high) / 2;
        final candidate = _channels(angle, mid);
        if (candidate.every((channel) => channel >= 0 && channel <= 1)) {
          low = mid;
          channels = candidate;
        } else {
          high = mid;
        }
      }
    }
    final fg = Color.fromARGB(
      255,
      (channels[0] * 255).round(),
      (channels[1] * 255).round(),
      (channels[2] * 255).round(),
    );
    return TileHueColors(
      fg,
      fg.withValues(alpha: bgAlpha),
      fg.withValues(alpha: borderAlpha),
    );
  }

  /// Closest folder swatch, accounting for wraparound at 360 degrees.
  static double snapToFolderHue(double hue) => folderHues.reduce((a, b) {
    double distance(double h) {
      final delta = (hue - h).abs() % 360;
      return math.min(delta, 360 - delta);
    }

    return distance(a) <= distance(b) ? a : b;
  });

  static List<double> _channels(double angle, double c) {
    final a = c * math.cos(angle);
    final b = c * math.sin(angle);
    final l = math
        .pow(lightness + .3963377774 * a + .2158037573 * b, 3)
        .toDouble();
    final m = math
        .pow(lightness - .1055613458 * a - .0638541728 * b, 3)
        .toDouble();
    final s = math
        .pow(lightness - .0894841775 * a - 1.2914855480 * b, 3)
        .toDouble();
    final linear = [
      4.0767416621 * l - 3.3077115913 * m + .2309699292 * s,
      -1.2684380046 * l + 2.6097574011 * m - .3413193965 * s,
      -.0041960863 * l - .7034186147 * m + 1.7076147010 * s,
    ];
    return linear
        .map(
          (v) =>
              v <= .0031308 ? 12.92 * v : 1.055 * math.pow(v, 1 / 2.4) - .055,
        )
        .toList();
  }
}
