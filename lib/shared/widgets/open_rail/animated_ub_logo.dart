// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../../core/config/motion.dart';
import '../../../core/config/spacing.dart';
import '../unbound_logo.dart';
import 'pixel_fx.dart';
import 'ub_logo_geometry.dart';
import 'ub_logo_painter.dart';

/// User interaction emitted by an animated Open mark.
enum UbLogoEventKind { hop, scatter, replay }

/// Logo action and its global position for optional page effects.
@immutable
class UbLogoEvent {
  /// A single user action on a visible logo.
  const UbLogoEvent(this.kind, this.globalRect);

  final UbLogoEventKind kind;
  final Rect globalRect;
}

/// Animated version of the shipped UnboundChat Open mark.
///
/// While still, this widget uses the exact shipped SVG. Animation frames use
/// [UbLogoPainter] so each pixel can move independently.
class AnimatedUbLogo extends StatefulWidget {
  /// Creates a logo in a stable [dimension] layout slot.
  const AnimatedUbLogo({
    required this.dimension,
    this.intro = false,
    this.alive = false,
    this.interactive = false,
    this.introOnceKey,
    this.semanticLabel,
    super.key,
  }) : assert(dimension > 0),
       assert(!interactive || semanticLabel != null);

  final double dimension;
  final bool intro;
  final bool alive;
  final bool interactive;
  final String? introOnceKey;
  final String? semanticLabel;

  static final StreamController<UbLogoEvent> _events =
      StreamController<UbLogoEvent>.broadcast();
  static final Set<_AnimatedUbLogoState> _interactive = {};
  static final Set<String> _introduced = {};

  /// Interactive logo actions for page-level easter eggs.
  static Stream<UbLogoEvent> get events => _events.stream;

  /// Scatter all visible interactive logo particles.
  static void scatterAll() {
    for (final state in _interactive.toList()) {
      if (state.mounted) state._scatterPixels();
    }
  }

  /// Deterministic scatter input for tests.
  @visibleForTesting
  static math.Random debugRandom = math.Random();

  /// Clear remembered intros between isolated tests.
  @visibleForTesting
  static void debugResetIntroductions() => _introduced.clear();

  @override
  State<AnimatedUbLogo> createState() => _AnimatedUbLogoState();
}

class _AnimatedUbLogoState extends State<AnimatedUbLogo>
    with TickerProviderStateMixin {
  late final AnimationController _draw = AnimationController(
    vsync: this,
    duration: AppMotionFx.logoDraw,
    value: 1,
  );
  late final AnimationController _pop = AnimationController(
    vsync: this,
    duration:
        AppMotionFx.logoPopDelay +
        AppMotionFx.logoPopStagger * (UbLogoGeometry.pixels.length - 1) +
        AppMotionFx.logoPop,
    value: 1,
  );
  late final AnimationController _float = AnimationController(
    vsync: this,
    duration: AppMotionFx.logoFloat,
  );
  late final AnimationController _hop = AnimationController(
    vsync: this,
    duration:
        AppMotionFx.logoHop +
        AppMotionFx.logoHopStagger * (UbLogoGeometry.pixels.length - 1),
  );
  late final AnimationController _scatter = AnimationController(
    vsync: this,
    duration: AppMotionFx.logoScatter,
  );
  Timer? _floatDelay;
  Timer? _scatterHold;
  bool _introStarted = false;
  List<Offset> _scatterOffsets = const [];
  List<double> _scatterRotations = const [];
  late final _animations = [_draw, _pop, _float, _hop, _scatter];
  late final _repaint = Listenable.merge(_animations);
  final _motionStatus = ValueNotifier<int>(0);

  void _onMotionStatus(AnimationStatus status) => _motionStatus.value++;

  @override
  void initState() {
    super.initState();
    for (final animation in _animations) {
      animation.addStatusListener(_onMotionStatus);
    }
    if (widget.interactive) AnimatedUbLogo._interactive.add(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = AppMotion.reduce(context);
    if (!_introStarted) {
      _introStarted = true;
      final key = widget.introOnceKey;
      final shouldIntro =
          widget.intro && (key == null || AnimatedUbLogo._introduced.add(key));
      if (shouldIntro && !reduced) {
        _draw.forward(from: 0);
        _pop.forward(from: 0);
        if (widget.alive) {
          _floatDelay = Timer(AppMotionFx.logoFloatIntroDelay, () {
            _floatDelay = null;
            _syncFloat();
          });
        }
      } else {
        _draw.value = 1;
        _pop.value = 1;
        _syncFloat();
      }
    } else {
      if (reduced) {
        _draw.value = 1;
        _pop.value = 1;
        _hop.stop();
        _hop.value = 0;
        _scatter.stop();
        _scatter.value = 0;
      }
      _syncFloat();
    }
  }

  void _syncFloat() {
    if (!mounted) return;
    AppMotion.syncRepeating(
      context,
      _float,
      active:
          widget.alive &&
          AppMotionFx.ambientLoopsEnabled &&
          TickerMode.valuesOf(context).enabled &&
          _scatter.value == 0 &&
          _floatDelay == null,
    );
  }

  @override
  void didUpdateWidget(AnimatedUbLogo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.interactive != widget.interactive) {
      if (widget.interactive) {
        AnimatedUbLogo._interactive.add(this);
      } else {
        AnimatedUbLogo._interactive.remove(this);
      }
    }
    if (oldWidget.alive != widget.alive) _syncFloat();
  }

  Rect _globalRect() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return Rect.zero;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  void _emit(UbLogoEventKind kind) {
    AnimatedUbLogo._events.add(UbLogoEvent(kind, _globalRect()));
  }

  void _tap() {
    _emit(UbLogoEventKind.hop);
    if (AppMotion.reduce(context)) return;
    _hop.forward(from: 0);
  }

  void _replay() {
    _emit(UbLogoEventKind.replay);
    if (AppMotion.reduce(context)) return;
    _draw.forward(from: 0);
    _pop.forward(from: 0);
  }

  void _scatterPixels() {
    _emit(UbLogoEventKind.scatter);
    if (AppMotion.reduce(context)) return;
    final random = AnimatedUbLogo.debugRandom;
    _scatterOffsets = List.generate(
      UbLogoGeometry.pixels.length,
      (_) => Offset(
        (random.nextDouble() * 2 - 1) * 450,
        (random.nextDouble() * 2 - 1) * 450,
      ),
    );
    _scatterRotations = List.generate(
      UbLogoGeometry.pixels.length,
      (_) => (random.nextDouble() * 2 - 1) * 110 * math.pi / 180,
    );
    _scatterHold?.cancel();
    _float.stop();
    _scatter.forward(from: 0).then((_) {
      if (!mounted) return;
      _scatterHold = Timer(AppMotionFx.logoScatterHold, () async {
        if (!mounted) return;
        await _scatter.reverse();
        if (mounted) _syncFloat();
      });
    });
    PixelFx.burstAt(
      context,
      target: context,
      spec: PixelBurst.logoScatter(widget.dimension),
    );
  }

  @override
  void dispose() {
    AnimatedUbLogo._interactive.remove(this);
    _floatDelay?.cancel();
    _scatterHold?.cancel();
    for (final animation in _animations) {
      animation.removeStatusListener(_onMotionStatus);
    }
    _motionStatus.dispose();
    _draw.dispose();
    _pop.dispose();
    _float.dispose();
    _hop.dispose();
    _scatter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final artworkSize = widget.dimension * UnboundLogo.opticalScale;
    final targetSize = widget.interactive
        ? math.max(widget.dimension, AppLayout.hitTarget)
        : widget.dimension;
    Widget artwork = AnimatedBuilder(
      // Only entering/leaving motion changes the widget tree. Animation values
      // repaint the isolated artwork directly, including at 120 Hz.
      animation: _motionStatus,
      builder: (context, _) {
        final active =
            (widget.alive && !AppMotion.reduce(context)) ||
            (_draw.isAnimating ||
                _pop.isAnimating ||
                _float.isAnimating ||
                _hop.isAnimating ||
                _scatter.isAnimating);
        if (!active) {
          return UnboundLogo(dimension: widget.dimension);
        }
        final floatAmount =
            widget.alive &&
                AppMotionFx.ambientLoopsEnabled &&
                !AppMotion.reduce(context)
            ? 1.0
            : 0.0;
        return SizedBox.square(
          dimension: widget.dimension,
          child: OverflowBox(
            minWidth: artworkSize,
            maxWidth: artworkSize,
            minHeight: artworkSize,
            maxHeight: artworkSize,
            child: RepaintBoundary(
              child: CustomPaint(
                size: Size.square(artworkSize),
                painter: _AnimatedLogoPainter(
                  animation: _repaint,
                  floatAmount: floatAmount,
                  frame: (floatAmount) => UbLogoPainter(
                    draw: _draw.value,
                    pop: _pop.value,
                    float: _float.value,
                    floatAmount: floatAmount,
                    hop: _hop.value,
                    scatter: _scatter.value,
                    scatterOffsets: _scatterOffsets,
                    scatterRotations: _scatterRotations,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    if (widget.interactive) {
      artwork = GestureDetector(
        onTap: _tap,
        onDoubleTap: _replay,
        behavior: HitTestBehavior.opaque,
        child: RawGestureDetector(
          gestures: {
            LongPressGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<
                  LongPressGestureRecognizer
                >(
                  () => LongPressGestureRecognizer(
                    duration: AppMotionFx.logoLongPress,
                  ),
                  (recognizer) => recognizer.onLongPress = _scatterPixels,
                ),
          },
          child: Center(child: artwork),
        ),
      );
    }
    final mark = Semantics(
      image: true,
      button: widget.interactive,
      label: widget.semanticLabel,
      onTap: widget.interactive ? _tap : null,
      onLongPress: widget.interactive ? _scatterPixels : null,
      child: ExcludeSemantics(
        child: SizedBox.square(dimension: targetSize, child: artwork),
      ),
    );
    return widget.semanticLabel == null && !widget.interactive
        ? ExcludeSemantics(child: mark)
        : mark;
  }
}

class _AnimatedLogoPainter extends CustomPainter {
  const _AnimatedLogoPainter({
    required this.animation,
    required this.floatAmount,
    required this.frame,
  }) : super(repaint: animation);

  final Listenable animation;
  final double floatAmount;
  final UbLogoPainter Function(double) frame;

  @override
  void paint(Canvas canvas, Size size) =>
      frame(floatAmount).paint(canvas, size);

  @override
  bool shouldRepaint(_AnimatedLogoPainter oldDelegate) =>
      oldDelegate.animation != animation ||
      oldDelegate.floatAmount != floatAmount;
}
