// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../core/config/motion.dart';
import '../../../core/config/open_rail_tokens.dart';
import 'ambient_motion.dart';
import 'pixel_fx.dart';

/// One pointer-transparent particle layer above the app's route content.
class PixelFxHost extends StatefulWidget {
  /// Wraps the app once, inside `MaterialApp.builder`.
  const PixelFxHost({required this.child, super.key});

  /// Existing route and overlay tree.
  final Widget child;

  /// Nearest host, if the effect was called within one.
  static PixelFxHostState? maybeOf(BuildContext context) =>
      context.findAncestorStateOfType<PixelFxHostState>();

  @override
  State<PixelFxHost> createState() => PixelFxHostState();
}

/// Host state exposed for effects and their lifecycle tests.
class PixelFxHostState extends State<PixelFxHost>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  final List<PixelFxParticle> _particles = [];
  Duration _elapsed = Duration.zero;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_tick);
  }

  /// Current ticker time, used as the birth time for new particles.
  Duration get elapsed => _ticker.isActive ? _elapsed : Duration.zero;

  /// Number of particles still alive.
  @visibleForTesting
  int get debugParticleCount => _particles.length;

  /// Whether a frame ticker is running.
  @visibleForTesting
  bool get debugTickerActive => _ticker.isActive;

  /// Keep one effect bounded even during repeated rapid input.
  static const int maxParticles = 400;

  /// Host-local dimensions.
  Size get size => (context.findRenderObject() as RenderBox).size;

  /// Convert a global position into this host's painter space.
  Offset localFromGlobal(Offset global) =>
      (context.findRenderObject() as RenderBox).globalToLocal(global);

  /// Add particles and start the ticker only when needed.
  void spawn(List<PixelFxParticle> particles) {
    if (particles.isEmpty || AppMotion.reduce(context)) return;
    if (!_ticker.isActive) _elapsed = Duration.zero;
    setState(() {
      _particles.addAll(particles);
      if (_particles.length > maxParticles) {
        _particles.removeRange(0, _particles.length - maxParticles);
      }
    });
    if (!_ticker.isActive) _ticker.start();
  }

  void _tick(Duration elapsed) {
    if (!mounted) return;
    setState(() {
      _elapsed = elapsed;
      _particles.removeWhere((p) => elapsed >= p.endsAt);
    });
    if (_particles.isEmpty) _ticker.stop();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduce(context) && _particles.isNotEmpty) {
      _particles.clear();
      _ticker.stop();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.passthrough,
    children: [
      AmbientMotion(child: widget.child),
      Positioned.fill(
        child: IgnorePointer(
          child: RepaintBoundary(
            child: CustomPaint(painter: _FxPainter(_particles, _elapsed)),
          ),
        ),
      ),
    ],
  );
}

class _FxPainter extends CustomPainter {
  const _FxPainter(this.particles, this.elapsed);

  final List<PixelFxParticle> particles;
  final Duration elapsed;

  @override
  void paint(Canvas canvas, Size size) {
    for (final particle in particles) {
      final age = elapsed - particle.born - particle.delay;
      if (age.isNegative) continue;
      final raw = (age.inMicroseconds / particle.duration.inMicroseconds).clamp(
        0.0,
        1.0,
      );
      final k = particle.trail
          ? AppMotion.easeTrail.transform(raw)
          : AppMotion.easeFx.transform(raw);
      final segments = particle.points.length - 1;
      final positionInPath = k * segments;
      final index = math.min(positionInPath.floor(), segments - 1);
      final localT = positionInPath - index;
      final point = Offset.lerp(
        particle.points[index],
        particle.points[index + 1],
        localT,
      )!;
      final scale = 1 - (particle.trail ? .5 : .65) * k;
      final opacity = particle.trail && k < .875
          ? 1.0
          : particle.trail
          ? (1 - k) / .125
          : 1 - k;
      final edge = particle.size * scale;
      canvas.save();
      canvas.translate(point.dx, point.dy);
      canvas.rotate(particle.rotation * k);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset.zero, width: edge, height: edge),
          Radius.circular(AppPixel.radiusFor(edge)),
        ),
        Paint()
          ..color = particle.color.withValues(
            alpha: particle.color.a * opacity.clamp(0, 1),
          ),
      );
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_FxPainter oldDelegate) =>
      oldDelegate.elapsed != elapsed || oldDelegate.particles != particles;
}
