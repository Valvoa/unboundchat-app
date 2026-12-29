// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/open_rail_tokens.dart';
import 'pixel_fx_anchor.dart';
import 'pixel_fx_host.dart';

/// Semantic colour for a particle preset.
enum PixelTone { accent, success, warning }

/// A burst's particle count, range, path, and timing.
@immutable
class PixelBurst {
  /// Creates a burst around a global point.
  const PixelBurst({
    this.n = 10,
    this.spread = 36,
    this.minSize = AppPixel.burstMin,
    this.maxSize = AppPixel.burstMax,
    this.direction,
    this.cone = 1.4,
    this.duration = AppMotionFx.burst,
    this.delayJitter = Duration.zero,
    this.gravity = 0,
    this.color,
    this.tone = PixelTone.accent,
    this.anchor = const Offset(.5, .5),
  });

  /// Number of squares in the burst.
  final int n;

  /// Distance travelled, before each square's random factor.
  final double spread;

  /// Smallest square side.
  final double minSize;

  /// Largest square side.
  final double maxSize;

  /// Center angle in radians, or null for all directions.
  final double? direction;

  /// Angular spread around [direction].
  final double cone;

  /// Base travel time before per-square jitter.
  final Duration duration;

  /// Maximum random start delay.
  final Duration delayJitter;

  /// Downward distance added at the end of travel.
  final double gravity;

  /// Optional colour instead of the active theme tone.
  final Color? color;

  /// Semantic theme colour used when [color] is absent.
  final PixelTone tone;

  /// Default source point within a target for [PixelFx.burstAt].
  final Offset anchor;

  /// Source point for copy feedback inside its button.
  static const Offset copyAnchor = Offset(.2, .5);

  /// Source point for a favorite action inside its row.
  static const Offset favoriteAnchor = Offset(.9, .3);

  /// Tool-on feedback.
  static const toolOn = PixelBurst(
    n: 7,
    spread: 22,
    direction: -math.pi / 2,
    cone: 1.6,
  );

  /// Copy feedback.
  static const copy = PixelBurst(
    n: 8,
    spread: 22,
    tone: PixelTone.success,
    anchor: copyAnchor,
  );

  /// Favorite feedback.
  static const favorite = PixelBurst(
    n: 14,
    spread: 40,
    tone: PixelTone.warning,
    anchor: favoriteAnchor,
  );

  /// Model star feedback.
  static const star = PixelBurst(n: 10, spread: 26, tone: PixelTone.warning);

  /// Key-save feedback.
  static const keySaved = PixelBurst(
    n: 24,
    spread: 70,
    tone: PixelTone.success,
  );

  /// Approval feedback.
  static const approved = PixelBurst(
    n: 18,
    spread: 60,
    tone: PixelTone.success,
  );

  /// End of onboarding feedback.
  static const onboardingFinish = PixelBurst(n: 30, spread: 120, maxSize: 7);

  /// Tip feedback.
  static const tip = PixelBurst(n: 26, spread: 80, maxSize: 7);

  /// Unlock feedback.
  static const unlock = PixelBurst(n: 30, spread: 90, maxSize: 7);

  /// Code-copy feedback.
  static const codeCopy = PixelBurst(n: 8, spread: 24, tone: PixelTone.success);

  /// Settings refresh feedback.
  static const settingsRefresh = PixelBurst(n: 8, spread: 20);

  /// Long-pressed logo feedback.
  static PixelBurst logoScatter(double size) =>
      PixelBurst(n: 22, spread: size * 1.4, maxSize: 6);
}

/// A curved path between two global rectangles.
@immutable
class PixelTrail {
  /// Creates a trail.
  const PixelTrail({
    this.n = 14,
    this.from = const Offset(.9, .1),
    this.to = const Offset(.1, .5),
    this.bend = 0,
    this.color,
  });

  /// Number of squares travelling along the curve.
  final int n;

  /// Fractional point within the source rectangle.
  final Offset from;

  /// Fractional point within the destination rectangle.
  final Offset to;

  /// Horizontal bend added to the curve's control point.
  final double bend;

  /// Optional colour instead of the active accent.
  final Color? color;

  /// Send bubble to assistant wait state.
  static const send = PixelTrail(
    n: 16,
    from: Offset(.1, .9),
    to: Offset(.05, .5),
  );

  /// Model row to header pill.
  static const modelPill = PixelTrail(
    n: 18,
    from: Offset(.05, .5),
    to: Offset(.1, .5),
  );

  /// PIN dots to lock logo.
  static const unlock = PixelTrail(
    n: 20,
    from: Offset(.5, .5),
    to: Offset(.5, .5),
  );
}

/// Pixel rain from the lower part of the current viewport.
@immutable
class PixelRain {
  /// Creates a rain effect.
  const PixelRain({this.n = 60, this.color, this.tone = PixelTone.accent});

  /// Number of upward-travelling squares.
  final int n;

  /// Optional colour instead of the theme tone.
  final Color? color;

  /// Semantic theme colour used when [color] is absent.
  final PixelTone tone;

  /// Word egg.
  static const word = PixelRain(n: 80);

  /// Pull egg.
  static const pull = PixelRain(n: 50);

  /// Developer mode egg.
  static const devMode = PixelRain();

  /// Prism egg.
  static const prism = PixelRain(n: 70);

  /// Pro welcome.
  static const proWelcome = PixelRain(tone: PixelTone.warning);
}

/// One particle in host-local coordinates.
@immutable
class PixelFxParticle {
  /// Immutable particle path and timing.
  const PixelFxParticle({
    required this.points,
    required this.size,
    required this.rotation,
    required this.delay,
    required this.duration,
    required this.color,
    required this.born,
    this.trail = false,
  });

  final List<Offset> points;
  final double size;
  final double rotation;
  final Duration delay;
  final Duration duration;
  final Color color;
  final Duration born;
  final bool trail;

  /// Lifetime including its initial delay.
  Duration get endsAt => born + delay + duration;
}

/// Global pixel bursts, trails, and rain drawn by [PixelFxHost].
abstract final class PixelFx {
  PixelFx._();

  /// Seed hook for deterministic visual tests.
  @visibleForTesting
  static math.Random debugRandom = math.Random();

  static Color _color(BuildContext c, PixelTone tone, Color? override) =>
      override ??
      switch (tone) {
        PixelTone.accent => c.chroma.accent,
        PixelTone.success => c.chroma.success,
        PixelTone.warning => c.chroma.warning,
      };

  static Offset _point(Rect rect, Offset fraction) => Offset(
    rect.left + rect.width * fraction.dx,
    rect.top + rect.height * fraction.dy,
  );

  /// Spawn a burst at a global point; skips all work under reduced motion.
  static void burst(
    BuildContext c,
    Offset globalCenter, [
    PixelBurst spec = const PixelBurst(),
  ]) {
    if (AppMotion.reduce(c)) return;
    final host = PixelFxHost.maybeOf(c);
    if (host == null) return;
    final random = debugRandom;
    final start = host.localFromGlobal(globalCenter);
    final color = _color(c, spec.tone, spec.color);
    host.spawn(
      List.generate(spec.n, (_) {
        final direction = spec.direction == null
            ? random.nextDouble() * math.pi * 2
            : spec.direction! + (random.nextDouble() - .5) * spec.cone;
        final distance = spec.spread * (.45 + random.nextDouble() * .8);
        final end =
            start +
            Offset(
              math.cos(direction) * distance,
              math.sin(direction) * distance + spec.gravity,
            );
        return PixelFxParticle(
          points: [start, end],
          size:
              spec.minSize +
              random.nextDouble() * (spec.maxSize - spec.minSize),
          rotation: (random.nextDouble() * 2 - 1) * math.pi / 2,
          delay: Duration(
            microseconds:
                (random.nextDouble() * spec.delayJitter.inMicroseconds).round(),
          ),
          duration: Duration(
            microseconds:
                (spec.duration.inMicroseconds * (.7 + random.nextDouble() * .6))
                    .round(),
          ),
          color: color,
          born: host.elapsed,
        );
      }),
    );
  }

  /// Spawn a burst at a point within a rendered widget.
  static void burstAt(
    BuildContext c, {
    required BuildContext target,
    Offset? anchor,
    PixelBurst spec = const PixelBurst(),
  }) {
    final render = target.findRenderObject();
    if (render is! RenderBox || !render.hasSize) return;
    final source = anchor ?? spec.anchor;
    burst(
      c,
      render.localToGlobal(
        Offset(render.size.width * source.dx, render.size.height * source.dy),
      ),
      spec,
    );
  }

  /// Spawn a curved trail between global rectangles.
  static void trail(
    BuildContext c,
    Rect fromGlobal,
    Rect toGlobal, [
    PixelTrail spec = const PixelTrail(),
  ]) {
    if (AppMotion.reduce(c)) return;
    final host = PixelFxHost.maybeOf(c);
    if (host == null) return;
    _spawnTrail(
      host,
      fromGlobal,
      toGlobal,
      spec,
      spec.color ?? c.chroma.accent,
    );
  }

  static void _spawnTrail(
    PixelFxHostState host,
    Rect fromGlobal,
    Rect toGlobal,
    PixelTrail spec,
    Color color,
  ) {
    final random = debugRandom;
    final start = host.localFromGlobal(_point(fromGlobal, spec.from));
    final end = host.localFromGlobal(_point(toGlobal, spec.to));
    host.spawn(
      List.generate(spec.n, (i) {
        final control = Offset(
          (start.dx + end.dx) / 2 +
              (random.nextDouble() * 2 - 1) * 40 +
              spec.bend,
          math.min(start.dy, end.dy) - 40 - random.nextDouble() * 60,
        );
        final samples = List.generate(9, (step) {
          final t = step / 8;
          final inverse = 1 - t;
          return start * (inverse * inverse) +
              control * (2 * inverse * t) +
              end * (t * t) +
              Offset(
                (random.nextDouble() * 2 - 1) * 3,
                (random.nextDouble() * 2 - 1) * 3,
              );
        });
        return PixelFxParticle(
          points: samples,
          size:
              AppPixel.trailMin +
              random.nextDouble() * (AppPixel.trailMax - AppPixel.trailMin),
          rotation: 8 * math.pi / 9,
          delay: AppMotionFx.trailStagger * i,
          duration:
              AppMotionFx.trail +
              Duration(
                microseconds:
                    (random.nextDouble() *
                            AppMotionFx.trailJitter.inMicroseconds)
                        .round(),
              ),
          color: color,
          born: host.elapsed,
          trail: true,
        );
      }),
    );
  }

  /// Spawn a trail to a named widget after its route transition.
  static void trailToAnchor(
    BuildContext c,
    Rect fromGlobal,
    PixelFxAnchorId to, {
    Duration delay = Duration.zero,
    PixelTrail spec = const PixelTrail(),
  }) {
    if (AppMotion.reduce(c)) return;
    final host = PixelFxHost.maybeOf(c);
    if (host == null) return;
    final color = spec.color ?? c.chroma.accent;
    Future<void>.delayed(delay, () {
      if (!host.mounted) return;
      final destination = PixelFxAnchor.rectOf(to);
      if (destination != null) {
        _spawnTrail(host, fromGlobal, destination, spec, color);
      }
    });
  }

  /// Spawn upward rain over the current host.
  static void rain(BuildContext c, [PixelRain spec = const PixelRain()]) {
    if (AppMotion.reduce(c)) return;
    final host = PixelFxHost.maybeOf(c);
    if (host == null) return;
    final random = debugRandom;
    final size = host.size;
    final color = _color(c, spec.tone, spec.color);
    host.spawn(
      List.generate(spec.n, (_) {
        final start = Offset(
          random.nextDouble() * size.width,
          size.height * (.2 + random.nextDouble() * .8),
        );
        final baseAngle = Directionality.of(c) == TextDirection.rtl
            ? -3 * math.pi / 4
            : -math.pi / 4;
        final angle = baseAngle + (random.nextDouble() - .5) * .6;
        final distance = size.height * .5 * (.45 + random.nextDouble() * .8);
        return PixelFxParticle(
          points: [
            start,
            start +
                Offset(math.cos(angle) * distance, math.sin(angle) * distance),
          ],
          size:
              AppPixel.rainMin +
              random.nextDouble() * (AppPixel.rainMax - AppPixel.rainMin),
          rotation: (random.nextDouble() * 2 - 1) * math.pi / 2,
          delay: Duration(
            microseconds:
                (random.nextDouble() *
                        AppMotionFx.rainSpawnWindow.inMicroseconds)
                    .round(),
          ),
          duration: Duration(
            microseconds:
                (AppMotionFx.rain.inMicroseconds *
                        (.7 + random.nextDouble() * .6))
                    .round(),
          ),
          color: color,
          born: host.elapsed,
        );
      }),
    );
  }
}
