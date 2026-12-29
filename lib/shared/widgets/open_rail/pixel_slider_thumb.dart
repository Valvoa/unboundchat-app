// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/config/spacing.dart';

/// Square slider thumb that enlarges and rotates while dragged.
class PixelSliderThumbShape extends SliderComponentShape {
  /// Reusable thumb shape for `SliderThemeData.thumbShape`.
  const PixelSliderThumbShape({required this.ringColor});

  /// The accent-container ring around the thumb.
  final Color ringColor;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) =>
      const Size.square(24);

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    final canvas = context.canvas;
    final active = activationAnimation.value;
    final fill = Color.lerp(
      sliderTheme.disabledThumbColor ?? Colors.transparent,
      sliderTheme.thumbColor ?? Colors.transparent,
      enableAnimation.value,
    )!;
    final ring = ringColor;
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(math.pi / 4 * active);
    canvas.scale(1 + .2 * active);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-14, -14, 28, 28),
        const Radius.circular(AppRadius.tile),
      ),
      Paint()..color = ring,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-10, -10, 20, 20),
        const Radius.circular(AppRadius.badge),
      ),
      Paint()..color = fill.withValues(alpha: enableAnimation.value),
    );
    canvas.restore();
  }
}
