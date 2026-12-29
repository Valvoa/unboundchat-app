// SPDX-License-Identifier: MIT
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../../core/config/motion.dart';
import 'ub_logo_geometry.dart';

/// Animated mark painter. Its still state is provided by the shipped SVG.
class UbLogoPainter extends CustomPainter {
  /// Current progress of each independent brand action.
  const UbLogoPainter({
    required this.draw,
    required this.pop,
    required this.float,
    required this.floatAmount,
    required this.hop,
    required this.scatter,
    required this.scatterOffsets,
    required this.scatterRotations,
  });

  final double draw;
  final double pop;
  final double float;
  final double floatAmount;
  final double hop;
  final double scatter;
  final List<Offset> scatterOffsets;
  final List<double> scatterRotations;

  static final Path _rail = Path()
    ..moveTo(489, 331)
    ..lineTo(320, 331)
    ..cubicTo(273, 331, 239, 368, 239, 418)
    ..lineTo(239, 637)
    ..cubicTo(239, 688, 275, 724, 322, 724)
    ..lineTo(344, 724)
    ..lineTo(344, 811)
    ..cubicTo(344, 829, 362, 838, 376, 826)
    ..lineTo(474, 724)
    ..lineTo(659, 724)
    ..cubicTo(708, 724, 739, 690, 739, 642)
    ..lineTo(739, 553);

  /// Rail geometry used by the painter, for comparison with the shipped SVG.
  @visibleForTesting
  static Path get debugRailPath => _rail;

  static final Shader _railShader = ui.Gradient.linear(
    const Offset(236, 818),
    const Offset(760, 304),
    UbLogoGeometry.railGradient,
    const [0, .46, 1],
  );
  static final Shader _cyanShader = ui.Gradient.linear(
    const Offset(575, 490),
    const Offset(828, 185),
    UbLogoGeometry.cyanGradient,
    const [0, .54, 1],
  );
  static final Shader _blueShader = ui.Gradient.linear(
    const Offset(735, 470),
    const Offset(820, 340),
    UbLogoGeometry.blueGradient,
    const [0, 1],
  );

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 1024, size.height / 1024);
    canvas.translate(15, -70);
    final railProgress = AppMotion.easeOut.transform(draw.clamp(0, 1));
    final rail = Path();
    for (final metric in _rail.computeMetrics()) {
      rail.addPath(
        metric.extractPath(0, metric.length * railProgress),
        Offset.zero,
      );
    }
    _stroke(
      canvas,
      rail,
      76,
      UbLogoGeometry.railGlowOuter.withValues(alpha: .06),
    );
    _stroke(
      canvas,
      rail,
      58,
      UbLogoGeometry.railGlowMiddle.withValues(alpha: .10),
    );
    _stroke(
      canvas,
      rail,
      44,
      UbLogoGeometry.railGlowInner.withValues(alpha: .14),
    );

    // The SVG paints each translucent glow layer across every pixel first.
    for (final width in const [38.0, 24.0]) {
      for (final kind in const ['cyan', 'blue', 'spark']) {
        canvas.saveLayer(
          null,
          Paint()
            ..color = Colors.white.withValues(alpha: width == 38 ? .05 : .09),
        );
        for (var i = 0; i < UbLogoGeometry.pixels.length; i++) {
          if (UbLogoGeometry.pixels[i].kind != kind) continue;
          _drawPixel(canvas, i, (rect, alpha) {
            final color = UbLogoGeometry.pixelGlow.withValues(alpha: alpha);
            canvas.drawRRect(rect, Paint()..color = color);
            canvas.drawRRect(
              rect,
              Paint()
                ..style = PaintingStyle.stroke
                ..strokeWidth = width
                ..strokeJoin = StrokeJoin.round
                ..color = color,
            );
          });
        }
        canvas.restore();
      }
    }

    _stroke(canvas, rail, 34, UbLogoGeometry.railOutline.withValues(alpha: .9));
    _stroke(canvas, rail, 27, UbLogoGeometry.railBody);
    _stroke(canvas, rail, 17, null, _railShader);
    _stroke(
      canvas,
      rail,
      5,
      UbLogoGeometry.railHighlight.withValues(alpha: .56),
    );

    // One opacity group matches the outline group in the shipped SVG.
    canvas.saveLayer(null, Paint()..color = Colors.white.withValues(alpha: .9));
    for (var i = 0; i < UbLogoGeometry.pixels.length; i++) {
      _drawPixel(canvas, i, (rect, alpha) {
        final color = UbLogoGeometry.railOutline.withValues(alpha: alpha);
        canvas.drawRRect(rect, Paint()..color = color);
        canvas.drawRRect(
          rect,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 12
            ..strokeJoin = StrokeJoin.round
            ..color = color,
        );
      });
    }
    canvas.restore();

    for (var i = 0; i < UbLogoGeometry.pixels.length; i++) {
      final pixel = UbLogoGeometry.pixels[i];
      _drawPixel(canvas, i, (rect, alpha) {
        if (pixel.kind == 'spark') {
          canvas.drawRRect(
            rect,
            Paint()..color = UbLogoGeometry.spark.withValues(alpha: alpha),
          );
          return;
        }
        canvas.drawRRect(
          rect,
          Paint()
            ..shader = pixel.kind == 'blue' ? _blueShader : _cyanShader
            ..color = Colors.white.withValues(alpha: alpha),
        );
        canvas.drawRRect(
          rect,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1
            ..color =
                (pixel.kind == 'blue'
                        ? UbLogoGeometry.pixelBlueStroke
                        : UbLogoGeometry.pixelCyanStroke)
                    .withValues(alpha: .42 * alpha),
        );
      });
    }
    canvas.restore();
  }

  void _stroke(
    Canvas canvas,
    Path path,
    double width,
    Color? color, [
    Shader? shader,
  ]) {
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = color ?? Colors.white
        ..shader = shader,
    );
  }

  void _drawPixel(
    Canvas canvas,
    int index,
    void Function(RRect, double) paint,
  ) {
    final pixel = UbLogoGeometry.pixels[index];
    final order = UbLogoGeometry.animationOrder.indexOf(index);
    final popTotal =
        AppMotionFx.logoPopDelay.inMilliseconds +
        (UbLogoGeometry.pixels.length - 1) *
            AppMotionFx.logoPopStagger.inMilliseconds +
        AppMotionFx.logoPop.inMilliseconds;
    final local =
        ((pop * popTotal -
                    AppMotionFx.logoPopDelay.inMilliseconds -
                    order * AppMotionFx.logoPopStagger.inMilliseconds) /
                AppMotionFx.logoPop.inMilliseconds)
            .clamp(0.0, 1.0);
    final popT = AppMotion.easeSpring.transform(local).clamp(0.0, 1.15);
    if (popT <= 0) return;
    final floatPhase =
        (float -
            order *
                AppMotionFx.logoFloatPhase.inMilliseconds /
                AppMotionFx.logoFloat.inMilliseconds) %
        1;
    final floatWave =
        floatAmount * (.5 - .5 * math.cos(2 * math.pi * floatPhase));
    final hopLocal =
        ((hop *
                        (AppMotionFx.logoHop.inMilliseconds +
                            (UbLogoGeometry.pixels.length - 1) *
                                AppMotionFx.logoHopStagger.inMilliseconds) -
                    order * AppMotionFx.logoHopStagger.inMilliseconds) /
                AppMotionFx.logoHop.inMilliseconds)
            .clamp(0.0, 1.0);
    final hopWave = hopLocal <= .4
        ? AppMotion.easeSpring.transform(hopLocal / .4)
        : AppMotion.easeSpring.transform((1 - hopLocal) / .6);
    final scatterT = AppMotion.easeSpring.transform(scatter.clamp(0, 1));
    final cx = pixel.x + pixel.width / 2;
    final cy = pixel.y + pixel.height / 2;
    final translation =
        Offset(
          -60 * (1 - popT) + 12 * floatWave + 28 * hopWave,
          60 * (1 - popT) - 16 * floatWave - 40 * hopWave,
        ) +
        (index < scatterOffsets.length
            ? scatterOffsets[index] * scatterT
            : Offset.zero);
    canvas.save();
    canvas.translate(cx + translation.dx, cy + translation.dy);
    canvas.rotate(
      index < scatterRotations.length ? scatterRotations[index] * scatterT : 0,
    );
    canvas.scale(popT);
    canvas.translate(-cx, -cy);
    paint(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(pixel.x, pixel.y, pixel.width, pixel.height),
        Radius.circular(pixel.radius),
      ),
      local,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(UbLogoPainter old) =>
      old.draw != draw ||
      old.pop != pop ||
      old.float != float ||
      old.floatAmount != floatAmount ||
      old.hop != hop ||
      old.scatter != scatter ||
      old.scatterOffsets != scatterOffsets ||
      old.scatterRotations != scatterRotations;
}
