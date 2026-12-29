// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/motion.dart';

/// Reveals a newly decoded generated image through square cells.
class PixelDissolve extends StatefulWidget {
  const PixelDissolve({required this.child, this.enabled = true, super.key});

  /// Starts the reveal when bytes arrive without replacing the child.
  final bool enabled;

  final Widget child;

  @override
  State<PixelDissolve> createState() => _PixelDissolveState();
}

class _PixelDissolveState extends State<PixelDissolve>
    with SingleTickerProviderStateMixin {
  late final AnimationController _reveal = AnimationController(
    vsync: this,
    duration: AppMotionFx.imageDissolve,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncToggle(context, _reveal, active: widget.enabled);
  }

  @override
  void didUpdateWidget(PixelDissolve oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled) {
      AppMotion.syncToggle(context, _reveal, active: widget.enabled);
    }
  }

  @override
  void dispose() {
    _reveal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.passthrough,
      children: [
        widget.child,
        if (widget.enabled && !AppMotion.reduce(context))
          Positioned.fill(
            child: IgnorePointer(
              child: AnimatedBuilder(
                animation: _reveal,
                builder: (context, _) => CustomPaint(
                  painter: _DissolvePainter(
                    progress: _reveal.value,
                    cover: context.chroma.surfaceRaised,
                    flash: context.chroma.accent,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _DissolvePainter extends CustomPainter {
  const _DissolvePainter({
    required this.progress,
    required this.cover,
    required this.flash,
  });

  final double progress;
  final Color cover;
  final Color flash;

  @override
  void paint(Canvas canvas, Size size) {
    if (progress >= 1) return;
    const cell = 14.0;
    final columns = (size.width / cell).ceil();
    final rows = (size.height / cell).ceil();
    final paint = Paint();
    for (var y = 0; y < rows; y++) {
      for (var x = 0; x < columns; x++) {
        final random = ((x * 73 + y * 151 + x * y * 19) % 997) / 997;
        final phase = progress * 1.25 - random * .9 - y / rows * .35;
        if (phase >= .2) continue;
        paint.color = phase < 0
            ? cover
            : flash.withValues(alpha: (1 - 5 * phase).clamp(0, 1));
        canvas.drawRect(Rect.fromLTWH(x * cell, y * cell, cell, cell), paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DissolvePainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.cover != cover ||
      oldDelegate.flash != flash;
}

/// Token-coloured diagonal stripes shown until image decoding completes.
class StripedImagePlaceholder extends StatelessWidget {
  const StripedImagePlaceholder({this.child, super.key});

  final Widget? child;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _StripePainter(
      base: context.chroma.surface,
      stripe: context.chroma.surfaceRaised,
    ),
    child: SizedBox.expand(child: Center(child: child)),
  );
}

class _StripePainter extends CustomPainter {
  const _StripePainter({required this.base, required this.stripe});

  final Color base;
  final Color stripe;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = base);
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    final paint = Paint()
      ..color = stripe
      ..strokeWidth = 10;
    for (var x = -size.height; x < size.width + size.height; x += 20) {
      canvas.drawLine(
        Offset(x.toDouble(), size.height),
        Offset(x + size.height, 0),
        paint,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _StripePainter oldDelegate) =>
      oldDelegate.base != base || oldDelegate.stripe != stripe;
}
