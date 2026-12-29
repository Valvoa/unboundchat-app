// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/open_rail_tokens.dart';

/// Quiet square-pixel atmosphere behind a page's content.
class PixelField extends StatefulWidget {
  /// [seed] keeps captures stable; [count] selects the page density.
  const PixelField({
    this.count = AppPixelField.count,
    this.seed,
    this.child,
    super.key,
  });

  final int count;
  final int? seed;

  /// Content placed above the field, inside the same hover region.
  /// SettingsScaffold should pass its body here so hover reaches the field.
  final Widget? child;

  @override
  State<PixelField> createState() => PixelFieldState();
}

class _FieldPixel {
  _FieldPixel(
    this.x,
    this.y,
    this.size,
    this.depth,
    this.vx,
    this.vy,
    this.life,
    this.maxLife,
  );

  double x;
  double y;
  final double size;
  final double depth;
  final double vx;
  final double vy;
  double life;
  final int maxLife;
}

class _FieldRepaint extends ChangeNotifier {
  void mark() => notifyListeners();
}

/// Tick and pointer state of the ambient field.
class PixelFieldState extends State<PixelField>
    with SingleTickerProviderStateMixin {
  late math.Random _random;
  late List<_FieldPixel> _pixels;
  late final Ticker _ticker = createTicker(_tick);
  Duration _last = Duration.zero;
  Offset _pointer = Offset.zero;
  Offset _parallax = Offset.zero;
  late final Offset Function() _parallaxOf = _currentParallax;
  final _FieldRepaint _repaint = _FieldRepaint();

  Offset _currentParallax() => _parallax;

  /// Current pointer offset, for hover behaviour tests.
  @visibleForTesting
  Offset get debugParallax => _parallax;

  /// First pixel age, for refresh-rate tests.
  @visibleForTesting
  double get debugFirstLife => _pixels.first.life;

  @override
  void initState() {
    super.initState();
    _seed();
  }

  void _seed() {
    _random = math.Random(widget.seed ?? 4771);
    _pixels = List.generate(widget.count, (_) => _newPixel(initial: true));
  }

  _FieldPixel _newPixel({required bool initial}) {
    final depth = .3 + _random.nextDouble() * .9;
    final size = _random.nextDouble() < AppPixelField.bigChance
        ? AppPixelField.bigMin +
              _random.nextDouble() *
                  (AppPixelField.bigMax - AppPixelField.bigMin)
        : AppPixelField.minSize +
              _random.nextDouble() *
                  (AppPixelField.maxSize - AppPixelField.minSize);
    final maxLife = 300 + _random.nextInt(501);
    return _FieldPixel(
      .35 + math.pow(_random.nextDouble(), .6) * .7,
      initial
          ? math.pow(_random.nextDouble(), 1.6) * .8
          : .2 + _random.nextDouble() * .6,
      size,
      depth,
      .05 + _random.nextDouble() * .18,
      -.05 - _random.nextDouble() * .16,
      initial ? _random.nextDouble() * 400 : 0.0,
      maxLife,
    );
  }

  @override
  void didUpdateWidget(PixelField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.seed != widget.seed || oldWidget.count != widget.count) {
      _seed();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  void _syncTicker() {
    final active =
        !AppMotion.reduce(context) &&
        AppMotionFx.ambientLoopsEnabled &&
        TickerMode.valuesOf(context).enabled;
    if (active && !_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
    } else if (!active && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _tick(Duration elapsed) {
    if (!mounted) return;
    final viewport = context.findRenderObject();
    final size = viewport is RenderBox && viewport.hasSize
        ? viewport.size
        : Size.zero;
    final frames = _last == Duration.zero
        ? 1.0
        : ((elapsed - _last).inMicroseconds / 16667).clamp(0.0, 3.0);
    _last = elapsed;
    for (var i = 0; i < _pixels.length; i++) {
      final pixel = _pixels[i];
      if (size.width > 0 && size.height > 0) {
        pixel.x += pixel.vx * pixel.depth * frames / size.width;
        pixel.y += pixel.vy * pixel.depth * frames / size.height;
      }
      pixel.life += frames;
      if (pixel.life >= pixel.maxLife || pixel.x > 1.1 || pixel.y < -.1) {
        _pixels[i] = _newPixel(initial: false);
      }
    }
    _parallax += (_pointer - _parallax) * AppPixelField.parallaxEase;
    _repaint.mark();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _repaint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _syncTicker();
    final field = IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _PixelFieldPainter(
            _pixels,
            context.chroma.accent,
            _parallaxOf,
            _repaint,
          ),
          child: const SizedBox.expand(),
        ),
      ),
    );
    return MouseRegion(
      opaque: false,
      onHover: (event) {
        final box = context.findRenderObject();
        if (box is RenderBox && box.hasSize) {
          _pointer = Offset(
            event.localPosition.dx / box.size.width * 2 - 1,
            event.localPosition.dy / box.size.height * 2 - 1,
          );
        }
      },
      child: widget.child == null
          ? field
          : Stack(
              fit: StackFit.passthrough,
              children: [
                Positioned.fill(child: field),
                widget.child!,
              ],
            ),
    );
  }
}

class _PixelFieldPainter extends CustomPainter {
  const _PixelFieldPainter(
    this.pixels,
    this.color,
    this.parallax,
    Listenable repaint,
  ) : super(repaint: repaint);

  final List<_FieldPixel> pixels;
  final Color color;
  final Offset Function() parallax;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint();
    for (final pixel in pixels) {
      final alpha =
          math.sin(math.pi * pixel.life / pixel.maxLife) *
          .5 *
          pixel.x.clamp(0, 1) *
          (1 - .6 * pixel.y.clamp(0, 1));
      if (alpha <= 0) continue;
      paint.color = color.withValues(alpha: color.a * alpha);
      final x =
          pixel.x * size.width +
          parallax().dx * AppPixelField.parallax * pixel.depth;
      final y =
          pixel.y * size.height +
          parallax().dy * AppPixelField.parallax * pixel.depth;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, y, pixel.size, pixel.size),
          Radius.circular(AppPixel.radiusFor(pixel.size)),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_PixelFieldPainter old) =>
      old.color != color || old.pixels != pixels;
}
