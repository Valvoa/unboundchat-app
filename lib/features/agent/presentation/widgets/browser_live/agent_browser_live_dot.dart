// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../../core/config/motion.dart';

/// The small "Live" status dot for the agent browser.
///
/// It breathes while the page is loading or the agent is acting. With reduced
/// motion, or when idle, it rests as a solid dot; the adjacent label carries
/// the same meaning in both cases.
class AgentBrowserLiveDot extends StatefulWidget {
  const AgentBrowserLiveDot({
    super.key,
    required this.color,
    required this.active,
    this.size = 7,
  });

  /// Dot and halo color.
  final Color color;

  /// Whether the browser is currently busy.
  final bool active;

  /// Diameter of the solid dot.
  final double size;

  @override
  State<AgentBrowserLiveDot> createState() => _AgentBrowserLiveDotState();
}

class _AgentBrowserLiveDotState extends State<AgentBrowserLiveDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: AppMotion.ambientSlow,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant AgentBrowserLiveDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _sync();
  }

  void _sync() {
    AppMotion.syncRepeating(
      context,
      _controller,
      active: widget.active,
      reverse: true,
      restingValue: 0,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final haloSize = widget.size * 2;
    final dot = Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
    );
    if (!widget.active || AppMotion.reduce(context)) {
      return SizedBox.square(
        dimension: haloSize,
        child: Center(child: dot),
      );
    }
    return RepaintBoundary(
      child: SizedBox.square(
        dimension: haloSize,
        child: AnimatedBuilder(
          animation: _controller,
          builder: (context, child) {
            final t = _controller.value;
            return Stack(
              alignment: Alignment.center,
              children: [
                Container(
                  width: widget.size + (haloSize - widget.size) * t,
                  height: widget.size + (haloSize - widget.size) * t,
                  decoration: BoxDecoration(
                    color: widget.color.withValues(alpha: 0.28 * (1 - t)),
                    shape: BoxShape.circle,
                  ),
                ),
                child!,
              ],
            );
          },
          child: dot,
        ),
      ),
    );
  }
}
