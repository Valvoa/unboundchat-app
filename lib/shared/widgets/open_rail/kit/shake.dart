// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

import '../../../../core/config/motion.dart';

/// Notifies a [ShakeTransition] to replay its rejection motion.
class ShakeController extends ChangeNotifier {
  /// Starts a new shake, including when one is already in progress.
  void shake() => notifyListeners();
}

/// Small horizontal rejection motion. Reduced motion keeps the child still.
class ShakeTransition extends StatefulWidget {
  const ShakeTransition({
    required this.controller,
    required this.child,
    this.amplitude = 6,
    this.duration = AppMotionFx.shakeField,
    super.key,
  });

  final ShakeController controller;
  final double amplitude;
  final Duration duration;
  final Widget child;

  @override
  State<ShakeTransition> createState() => _ShakeTransitionState();
}

class _ShakeTransitionState extends State<ShakeTransition>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animation = AnimationController(
    vsync: this,
    duration: widget.duration,
  );

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_shake);
  }

  void _shake() {
    if (AppMotion.reduce(context)) {
      _animation.stop();
      _animation.value = 0;
    } else {
      _animation.forward(from: 0);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduce(context)) {
      _animation.stop();
      _animation.value = 0;
    }
  }

  @override
  void didUpdateWidget(ShakeTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_shake);
      widget.controller.addListener(_shake);
    }
    if (oldWidget.duration != widget.duration) {
      _animation.duration = widget.duration;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_shake);
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _animation,
    child: widget.child,
    builder: (context, child) {
      final t = _animation.value;
      final points = [
        0.0,
        -widget.amplitude,
        widget.amplitude * 5 / 6,
        -widget.amplitude / 2,
        0.0,
      ];
      final segment = (t * 4).clamp(0.0, 3.99999);
      final index = segment.floor();
      final dx = t >= 1
          ? 0.0
          : points[index] +
                (points[index + 1] - points[index]) * (segment - index);
      return Transform.translate(
        offset: Offset(AppMotion.reduce(context) ? 0 : dx, 0),
        child: child,
      );
    },
  );
}
