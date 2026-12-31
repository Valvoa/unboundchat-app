// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/open_rail_tokens.dart';
import '../../../core/config/spacing.dart';
import 'ambient_motion.dart';

/// Surface with a border gap and three luminous pixels at its top end.
class OpenCornerBox extends StatefulWidget {
  /// Creates an Open Rail surface around [child].
  const OpenCornerBox({
    required this.child,
    this.radius = AppRadius.l,
    this.hot = false,
    this.animatePixels = true,
    this.pixelColor,
    this.borderColor,
    this.hotBorderColor,
    this.background,
    this.shadow,
    this.padding,
    this.clipBehavior = Clip.none,
    super.key,
  });

  final Widget child;
  final double radius;
  final bool hot;

  /// Recovery surfaces keep the signature corner static.
  final bool animatePixels;
  final Color? pixelColor;
  final Color? borderColor;
  final Color? hotBorderColor;
  final Color? background;
  final List<BoxShadow>? shadow;
  final EdgeInsetsGeometry? padding;
  final Clip clipBehavior;

  @override
  State<OpenCornerBox> createState() => _OpenCornerBoxState();
}

class _OpenCornerBoxState extends State<OpenCornerBox>
    with AmbientDecoration<OpenCornerBox> {
  final _float = ValueNotifier<double>(0);

  @override
  void onAmbientTick(Duration delta) {
    _float.value =
        (_float.value +
            delta.inMicroseconds / AppMotionFx.openCornerFloat.inMicroseconds) %
        1;
  }

  ScrollPosition? _scroll;
  bool _checkPending = false;
  bool _inView = true;

  // Cached list rows and SingleChildScrollView children remain mounted with
  // TickerMode enabled even after scrolling completely past the viewport.
  void _checkAfterLayout() {
    if (_checkPending) return;
    _checkPending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkPending = false;
      if (!mounted || _scroll == null) return;
      final box = context.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) return;
      final viewport = RenderAbstractViewport.maybeOf(box);
      if (viewport == null) return;
      final bounds = MatrixUtils.transformRect(
        box.getTransformTo(viewport),
        box.paintBounds,
      );
      final visible = bounds.overlaps(viewport.paintBounds);
      if (_inView == visible) return;
      _inView = visible;
      syncAmbientMotion(active: visible);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateMotion();
  }

  @override
  void didUpdateWidget(OpenCornerBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.animatePixels != oldWidget.animatePixels) _updateMotion();
  }

  void _updateMotion() {
    final enabled =
        widget.animatePixels &&
        AppMotionFx.ambientLoopsEnabled &&
        TickerMode.valuesOf(context).enabled &&
        !AppMotion.reduce(context);
    final scroll = enabled ? Scrollable.maybeOf(context)?.position : null;
    if (scroll != _scroll) {
      _scroll?.removeListener(_checkAfterLayout);
      _scroll = scroll;
      _scroll?.addListener(_checkAfterLayout);
      _inView = scroll == null;
    }
    if (scroll != null) {
      // A resize can reveal a cached row without changing the scroll offset.
      MediaQuery.maybeSizeOf(context);
      _checkAfterLayout();
    }
    syncAmbientMotion(active: enabled && _inView);
  }

  @override
  void dispose() {
    _scroll?.removeListener(_checkAfterLayout);
    _float.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(
        end: widget.hot
            ? widget.hotBorderColor ?? chroma.openCornerBorderHot
            : widget.borderColor ?? chroma.openCornerBorder,
      ),
      duration: AppMotion.reduce(context) ? Duration.zero : AppMotion.fast,
      builder: (context, border, _) => TweenAnimationBuilder<double>(
        tween: Tween<double>(end: widget.hot ? 1 : 0),
        duration: AppMotion.reduce(context) ? Duration.zero : AppMotion.slow,
        curve: AppMotion.easeOut,
        builder: (context, value, child) {
          final gap =
              AppOpenCorner.gapRest +
              (AppOpenCorner.gapFocus - AppOpenCorner.gapRest) * value;
          return DecoratedBox(
            decoration: BoxDecoration(
              color: widget.background,
              borderRadius: BorderRadius.circular(widget.radius),
              boxShadow: widget.shadow,
            ),
            child: Stack(
              clipBehavior: widget.clipBehavior,
              children: [
                CustomPaint(
                  foregroundPainter: OpenCornerPainter(
                    gap: gap,
                    radius: widget.radius,
                    color: border ?? chroma.openCornerBorder,
                    rtl: rtl,
                  ),
                  child: Padding(
                    padding: widget.padding ?? EdgeInsets.zero,
                    child: child,
                  ),
                ),
                PositionedDirectional(
                  end: 0,
                  top: 0,
                  width: gap,
                  height: gap,
                  child: IgnorePointer(
                    child: Transform.flip(
                      flipX: rtl,
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(end: widget.hot ? 1 : 0),
                        duration: AppMotion.accessible(context, AppMotion.med),
                        builder: (context, opacity, _) => RepaintBoundary(
                          child: CustomPaint(
                            painter: OpenCornerPixelsPainter(
                              floatAnimation: _float,
                              gap: gap,
                              hot: opacity,
                              color: widget.pixelColor ?? chroma.accent,
                              floatEnabled:
                                  widget.animatePixels &&
                                  !AppMotion.reduce(context) &&
                                  AppMotionFx.ambientLoopsEnabled,
                            ),
                            child: const SizedBox.expand(),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        },
        child: widget.child,
      ),
    );
  }
}

/// Three accent pixels painted in one layer beside the open border.
class OpenCornerPixelsPainter extends CustomPainter {
  /// Repaints for the shared float controller without rebuilding layout.
  OpenCornerPixelsPainter({
    required this.floatAnimation,
    required this.gap,
    required this.hot,
    required this.color,
    required this.floatEnabled,
  }) : super(repaint: floatAnimation);

  /// Shared animation for all three pixels.
  final ValueListenable<double> floatAnimation;

  /// Side of the open square in logical pixels.
  final double gap;

  /// Hot-state opacity progress.
  final double hot;

  /// Pixel colour supplied by the surface.
  final Color color;

  /// Whether ambient motion is allowed.
  final bool floatEnabled;

  @override
  void paint(Canvas canvas, Size size) {
    for (var index = 0; index < 3; index++) {
      final pixelSize = [5.0, 4.0, 3.0][index];
      final base = switch (index) {
        0 => Offset(1, gap - 5 - pixelSize),
        1 => Offset(gap * .45, gap * .35),
        _ => Offset(gap - 5, 1),
      };
      final offset =
          AppOpenCorner.floatPhases[index].inMilliseconds /
          AppMotionFx.openCornerFloat.inMilliseconds;
      final wave = floatEnabled
          ? .5 - .5 * math.cos(2 * math.pi * (floatAnimation.value + offset))
          : 0.0;
      final position = base + AppOpenCorner.floatAmplitude * wave;
      final rest = index == 2
          ? AppOpenCorner.pixelOpacityRestSmall
          : AppOpenCorner.pixelOpacityRest;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(position.dx, position.dy, pixelSize, pixelSize),
          const Radius.circular(AppOpenCorner.pixelRadius),
        ),
        Paint()
          ..color = color.withValues(
            alpha: rest + (AppOpenCorner.pixelOpacityHot - rest) * hot,
          ),
      );
    }
  }

  @override
  bool shouldRepaint(OpenCornerPixelsPainter old) =>
      old.floatAnimation != floatAnimation ||
      old.gap != gap ||
      old.hot != hot ||
      old.color != color ||
      old.floatEnabled != floatEnabled;
}

/// Border painter that omits a square at the top trailing corner.
class OpenCornerPainter extends CustomPainter {
  /// Creates the border geometry.
  const OpenCornerPainter({
    required this.gap,
    required this.radius,
    required this.color,
    required this.rtl,
  });

  final double gap;
  final double radius;
  final Color color;
  final bool rtl;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rectangle = Offset.zero & size;
    final cut = rtl
        ? Rect.fromLTWH(0, 0, gap, gap)
        : Rect.fromLTWH(size.width - gap, 0, gap, gap);
    final clipping = Path.combine(
      PathOperation.difference,
      Path()..addRect(rectangle),
      Path()..addRect(cut),
    );
    canvas.save();
    canvas.clipPath(clipping);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rectangle.deflate(.5), Radius.circular(radius)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = color,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(OpenCornerPainter oldDelegate) =>
      oldDelegate.gap != gap ||
      oldDelegate.radius != radius ||
      oldDelegate.color != color ||
      oldDelegate.rtl != rtl;
}
