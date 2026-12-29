// SPDX-License-Identifier: MIT
import 'dart:math' as math;
import 'dart:ui';

/// A rounded pixel in the canonical Open mark.
class UbLogoPixel {
  /// Artwork-space geometry and paint group.
  const UbLogoPixel(
    this.x,
    this.y,
    this.width,
    this.height,
    this.radius,
    this.kind,
  );

  final double x;
  final double y;
  final double width;
  final double height;
  final double radius;
  final String kind;

  /// Distance to the nearer open end of the rail.
  double get animationDistance {
    final cx = x + width / 2;
    final cy = y + height / 2;
    return math.min(
      math.sqrt(math.pow(cx - 489, 2) + math.pow(cy - 331, 2)),
      math.sqrt(math.pow(cx - 739, 2) + math.pow(cy - 553, 2)),
    );
  }
}

/// SVG geometry transcribed from the approved Open mark.
abstract final class UbLogoGeometry {
  UbLogoGeometry._();

  /// The exact SVG rail path data, pinned by a source test.
  static const String railPath =
      'M 489 331 H 320 C 273 331 239 368 239 418 V 637 C 239 688 275 724 322 724 H 344 V 811 C 344 829 362 838 376 826 L 474 724 H 659 C 708 724 739 690 739 642 V 553';

  /// The 24 rounded rectangles, in SVG document order.
  static const List<UbLogoPixel> pixels = [
    UbLogoPixel(577, 403, 85, 86, 11, 'cyan'),
    UbLogoPixel(676, 316, 66, 69, 8, 'cyan'),
    UbLogoPixel(673, 218, 41, 43, 4, 'cyan'),
    UbLogoPixel(582, 310, 32, 33, 3, 'cyan'),
    UbLogoPixel(781, 283, 29, 29, 3, 'cyan'),
    UbLogoPixel(803, 182, 22, 24, 2, 'cyan'),
    UbLogoPixel(560, 269, 14, 15, 1, 'cyan'),
    UbLogoPixel(534, 301, 13, 13, 1, 'cyan'),
    UbLogoPixel(513, 331, 12, 12, 1, 'cyan'),
    UbLogoPixel(593, 219, 10, 10, 1, 'cyan'),
    UbLogoPixel(765, 234, 9, 9, 1, 'cyan'),
    UbLogoPixel(852, 355, 8, 8, 1, 'cyan'),
    UbLogoPixel(479, 313, 21, 22, 1, 'cyan'),
    UbLogoPixel(488, 302, 22, 22, 1, 'cyan'),
    UbLogoPixel(500, 320, 14, 14, 1, 'cyan'),
    UbLogoPixel(514, 331, 11, 12, 1, 'cyan'),
    UbLogoPixel(717, 527, 12, 12, 1, 'cyan'),
    UbLogoPixel(727, 536, 18, 18, 1, 'cyan'),
    UbLogoPixel(741, 542, 14, 14, 1, 'cyan'),
    UbLogoPixel(727, 436, 33, 34, 3, 'blue'),
    UbLogoPixel(799, 386, 18, 18, 2, 'blue'),
    UbLogoPixel(751, 500, 12, 12, 1, 'blue'),
    UbLogoPixel(737, 516, 10, 9, 1, 'blue'),
    UbLogoPixel(769, 482, 3, 3, 0.7, 'spark'),
  ];

  /// Pixel indices ordered from the nearer rail opening.
  static final List<int> animationOrder = List.generate(pixels.length, (i) => i)
    ..sort(
      (a, b) =>
          pixels[a].animationDistance.compareTo(pixels[b].animationDistance),
    );

  /// Mark colors copied from the shipped SVG; no theme substitution.
  static const Color railGlowOuter = Color(0xFF118FE6);
  static const Color railGlowMiddle = Color(0xFF1AA9F2);
  static const Color railGlowInner = Color(0xFF29DFFF);
  static const Color railOutline = Color(0xFF0D67BB);
  static const Color railBody = Color(0xFF3BA8F3);
  static const Color railHighlight = Color(0xFFD2FFFF);
  static const Color pixelGlow = Color(0xFF27DFFF);
  static const Color pixelCyanStroke = Color(0xFFB9FFFF);
  static const Color pixelBlueStroke = Color(0xFF7DEEFF);
  static const Color spark = Color(0xFFC9FFFF);
  static const List<Color> railGradient = [
    Color(0xFF74EFFF),
    Color(0xFF9CFFFF),
    Color(0xFF54DFFF),
  ];
  static const List<Color> cyanGradient = [
    Color(0xFF87F7FF),
    Color(0xFF5CE8FF),
    Color(0xFF9CFFFF),
  ];
  static const List<Color> blueGradient = [
    Color(0xFF33C9EF),
    Color(0xFF188AC4),
  ];
}
