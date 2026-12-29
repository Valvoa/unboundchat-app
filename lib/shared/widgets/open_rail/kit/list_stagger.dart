// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/motion.dart';

/// Remembers a first-view reveal for one session, without persisted state.
class FirstViewOnce {
  FirstViewOnce(this.key);

  final Object key;
  static final Set<Object> _seen = {};

  /// Call once in initState, not build, so rebuilds keep the same reveal.
  bool claim() => _seen.add(key);

  @visibleForTesting
  static void clearForTesting() => _seen.clear();
}

/// Bounded list entrance: a six-pixel rise and fade, capped at item 24.
class StaggeredReveal extends StatefulWidget {
  const StaggeredReveal({
    required this.index,
    required this.child,
    this.enabled = true,
    this.step = AppMotion.stagger,
    super.key,
  });

  final int index;
  final bool enabled;
  final Duration step;
  final Widget child;

  @override
  State<StaggeredReveal> createState() => _StaggeredRevealState();
}

class _StaggeredRevealState extends State<StaggeredReveal>
    with SingleTickerProviderStateMixin {
  late final AnimationController _arrival = AnimationController(vsync: this);
  bool _started = false;
  double _delayFraction = 0;

  void _start() {
    if (!widget.enabled || AppMotion.reduce(context)) {
      _arrival.stop();
      _arrival.value = 1;
      return;
    }
    if (_started) return;
    _started = true;
    final delay = widget.step * widget.index.clamp(0, 24);
    final total = delay + AppMotion.slow;
    _delayFraction = delay.inMicroseconds / total.inMicroseconds;
    _arrival.duration = total;
    _arrival.forward(from: 0);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _start();
  }

  @override
  void didUpdateWidget(StaggeredReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled ||
        oldWidget.index != widget.index) {
      _started = false;
      _start();
    }
  }

  @override
  void dispose() {
    _arrival.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _arrival,
    child: widget.child,
    builder: (context, child) {
      final value = AppMotion.easeOut.transform(
        ((_arrival.value - _delayFraction) / (1 - _delayFraction)).clamp(
          0.0,
          1.0,
        ),
      );
      return Opacity(
        opacity: value,
        child: Transform.translate(
          offset: Offset(0, AppMotion.reduce(context) ? 0 : 6 * (1 - value)),
          child: child,
        ),
      );
    },
  );
}
