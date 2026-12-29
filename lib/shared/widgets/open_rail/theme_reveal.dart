// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../../core/errors/exceptions.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../core/config/motion.dart';

/// Capture boundary and old-frame overlay for an explicit theme change.
/// Platform views appear blank in the captured frame.
class ThemeRevealHost extends StatefulWidget {
  /// Wraps the app's visible tree.
  const ThemeRevealHost({
    required this.child,
    this.followSystem = false,
    this.captureAllowed = true,
    this.captureScope,
    this.onPlatformBrightnessChanged,
    this.debugAllowSystemCapture,
    this.debugCapture,
    super.key,
  });

  final Widget child;
  final bool followSystem;

  /// False while private content is locked or its account is not ready.
  final bool captureAllowed;

  /// Identity/readiness generation owning pixels in [child].
  /// Changing this discards captures, including asynchronous captures in flight.
  final Object? captureScope;

  /// Called on the first build and on every platform brightness change so
  /// desktop title-bar chrome stays in sync even in Light and Dark modes.
  final ValueChanged<Brightness>? onPlatformBrightnessChanged;

  /// Test seam for a retained frame that cannot be captured.
  @visibleForTesting
  final bool Function()? debugAllowSystemCapture;

  /// Exercises a platform capture refusal without replacing theme application.
  @visibleForTesting
  final Future<ui.Image?> Function()? debugCapture;

  /// Whether the real host has painted a frame without a reveal cover.
  static bool isUncovered(BuildContext context) =>
      context.findAncestorStateOfType<_ThemeRevealHostState>()?._isUncovered ??
      false;

  @override
  State<ThemeRevealHost> createState() => _ThemeRevealHostState();
}

class _ThemeRevealHostState extends State<ThemeRevealHost>
    with SingleTickerProviderStateMixin {
  final GlobalKey _boundaryKey = GlobalKey();
  late final AnimationController _reveal;
  ui.Image? _oldImage;
  Offset _center = Offset.zero;
  Completer<void>? _pendingReveal;
  bool _explicitRunActive = false;
  Brightness? _platformBrightness;
  int _platformRevision = 0;
  int _privacyRevision = 0;
  bool _privacyFramePainted = false;
  bool _uncoveredFramePainted = false;

  bool get _isUncovered =>
      widget.captureAllowed &&
      _privacyFramePainted &&
      !_explicitRunActive &&
      _oldImage == null &&
      _uncoveredFramePainted;

  @override
  void initState() {
    super.initState();
    _reveal = AnimationController(
      vsync: this,
      duration: AppMotionFx.themeReveal,
    );
    _markPrivacyFrameAfterPaint();
  }

  @override
  void didUpdateWidget(ThemeRevealHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.captureAllowed != widget.captureAllowed ||
        oldWidget.captureScope != widget.captureScope) {
      _privacyRevision++;
      _privacyFramePainted = false;
      _discardCapture();
      _markPrivacyFrameAfterPaint();
    }
  }

  void _markPrivacyFrameAfterPaint() {
    final revision = _privacyRevision;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && revision == _privacyRevision) {
        _privacyFramePainted = true;
      }
    });
  }

  void _discardCapture() {
    _platformRevision++;
    _reveal.stop();
    final image = _oldImage;
    _oldImage = null;
    // An explicit run owns its image in finally. System captures are owned here.
    if (!_explicitRunActive) image?.dispose();
    final pending = _pendingReveal;
    if (pending != null && !pending.isCompleted) pending.complete();
  }

  bool _mayPublish(int revision) =>
      mounted &&
      widget.captureAllowed &&
      !AppMotion.reduce(context) &&
      revision == _privacyRevision;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = MediaQuery.platformBrightnessOf(context);
    final previous = _platformBrightness;
    _platformBrightness = brightness;
    if (AppMotion.reduce(context)) _discardCapture();
    if (previous == brightness) return;
    widget.onPlatformBrightnessChanged?.call(brightness);
    if (!widget.followSystem ||
        !widget.captureAllowed ||
        !_privacyFramePainted ||
        previous == null ||
        AppMotion.reduce(context) ||
        ThemeReveal._isCapturing) {
      return;
    }
    final boundary = _boundaryKey.currentContext?.findRenderObject();
    if (boundary is! _RetainedFrameBoundary || !boundary.hasSize) return;
    final capture = widget.debugAllowSystemCapture?.call() == false
        ? null
        : boundary.captureRetainedFrame(
            pixelRatio: MediaQuery.devicePixelRatioOf(context),
          );
    if (capture == null) return;
    final revision = ++_platformRevision;
    _oldImage?.dispose();
    _oldImage = capture;
    _uncoveredFramePainted = false;
    _center = boundary.size.center(Offset.zero);
    _reveal.reset();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || revision != _platformRevision) return;
      _reveal.forward(from: 0).then((_) {
        if (!mounted || revision != _platformRevision) return;
        setState(() => _oldImage = null);
        capture.dispose();
      });
    });
  }

  Future<void> run(Offset tapGlobal, FutureOr<void> Function() apply) async {
    if (!ThemeReveal._isCapturing) {
      _platformRevision++;
      if (_oldImage case final image?) {
        _reveal.stop();
        setState(() => _oldImage = null);
        image.dispose();
      }
    }
    if (!widget.captureAllowed ||
        AppMotion.reduce(context) ||
        ThemeReveal._isCapturing) {
      await apply();
      return;
    }
    // Reserve ownership before the asynchronous capture. Concurrent choices
    // still apply their intent, but cannot borrow or release this run's image.
    ThemeReveal._isCapturing = true;
    _explicitRunActive = true;
    ui.Image? ownedCapture;
    try {
      // Capture is optional; apply() still changes the theme if it fails.
      final privacyRevision = _privacyRevision;
      final capture = await _capture(tapGlobal).onError((Object error, _) {
        AppLogger.instance.event(
          LogEvents.uiThemeCaptureDegraded,
          fields: {
            'entityKind': LogValue.token('theme_reveal'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.themeCaptureFailed),
          },
          error: error,
        );
        return null;
      });
      ownedCapture = capture;
      if (capture == null || !_mayPublish(privacyRevision)) {
        await apply();
        return;
      }
      await apply();
      if (!_mayPublish(privacyRevision)) return;
      setState(() {
        _oldImage = capture;
        _uncoveredFramePainted = false;
      });
      await WidgetsBinding.instance.endOfFrame;
      if (!_mayPublish(privacyRevision)) return;
      final done = Completer<void>();
      _pendingReveal = done;
      unawaited(
        _reveal.forward(from: 0).then((_) {
          if (!done.isCompleted) done.complete();
        }),
      );
      await done.future;
    } finally {
      ThemeReveal._isCapturing = false;
      _explicitRunActive = false;
      _pendingReveal = null;
      if (mounted && identical(_oldImage, ownedCapture)) {
        setState(() => _oldImage = null);
      }
      ownedCapture?.dispose();
    }
  }

  Future<ui.Image?> _capture(Offset tapGlobal) async {
    if (widget.debugCapture case final capture?) return capture();
    // A tapped InkWell marks the current frame dirty before its callback.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return null;
    final boundary = _boundaryKey.currentContext?.findRenderObject();
    if (boundary is! RenderRepaintBoundary || !boundary.hasSize) return null;
    _center = boundary.globalToLocal(tapGlobal);
    return boundary.toImage(pixelRatio: MediaQuery.devicePixelRatioOf(context));
  }

  @override
  void dispose() {
    _platformRevision++;
    if (!_explicitRunActive) _oldImage?.dispose();
    final pending = _pendingReveal;
    if (pending != null && !pending.isCompleted) pending.complete();
    _reveal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_uncoveredFramePainted && _oldImage == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _oldImage == null) _uncoveredFramePainted = true;
      });
    }
    return Stack(
      fit: StackFit.passthrough,
      children: [
        _RetainedFrameWidget(key: _boundaryKey, child: widget.child),
        if (_oldImage case final image? when widget.captureAllowed)
          Positioned.fill(
            key: const ValueKey('themeRevealOverlay'),
            child: IgnorePointer(
              child: AnimatedBuilder(
                animation: _reveal,
                builder: (context, _) => CustomPaint(
                  painter: _OldThemePainter(
                    image,
                    _center,
                    AppMotion.easeFx.transform(_reveal.value),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _RetainedFrameWidget extends SingleChildRenderObjectWidget {
  const _RetainedFrameWidget({super.key, required super.child});

  @override
  _RetainedFrameBoundary createRenderObject(BuildContext context) =>
      _RetainedFrameBoundary();
}

class _RetainedFrameBoundary extends RenderRepaintBoundary {
  /// Read the last painted layer while the next frame is being built. The
  /// ordinary boundary API asserts when that next frame is already dirty.
  ui.Image? captureRetainedFrame({required double pixelRatio}) {
    final retained = layer;
    if (retained is! OffsetLayer) return null;
    return retained.toImageSync(Offset.zero & size, pixelRatio: pixelRatio);
  }
}

/// Starts a circular reveal from the tap point after capturing the old frame.
abstract final class ThemeReveal {
  ThemeReveal._();

  static bool _isCapturing = false;

  /// True while the Material theme change must happen without its own tween.
  static bool get isCapturing => _isCapturing;

  /// Applies a theme or accent change and reveals it from [tapGlobal].
  static Future<void> run(
    BuildContext c, {
    required Offset tapGlobal,
    required FutureOr<void> Function() apply,
  }) async {
    final host = c.findAncestorStateOfType<_ThemeRevealHostState>();
    if (host == null) {
      await apply();
      return;
    }
    await host.run(tapGlobal, apply);
  }
}

class _OldThemePainter extends CustomPainter {
  const _OldThemePainter(this.image, this.center, this.progress);

  final ui.Image image;
  final Offset center;
  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    final radius =
        [
          Offset.zero,
          Offset(size.width, 0),
          Offset(0, size.height),
          Offset(size.width, size.height),
        ].map((corner) => (corner - center).distance).reduce(math.max) *
        progress;
    final whole = Path()..addRect(Offset.zero & size);
    final hole = Path()
      ..addOval(Rect.fromCircle(center: center, radius: radius));
    canvas.save();
    canvas.clipPath(Path.combine(PathOperation.difference, whole, hole));
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Offset.zero & size,
      Paint(),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_OldThemePainter old) =>
      old.image != image || old.center != center || old.progress != progress;
}
