// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';

/// Square status mark shared by the legacy and runtime activity rails.
/// The solid mark stays visible when motion is reduced.
class AgentTimelineNode extends StatefulWidget {
  const AgentTimelineNode({
    super.key,
    required this.color,
    this.running = false,
  });

  final Color color;
  final bool running;

  @override
  State<AgentTimelineNode> createState() => _AgentTimelineNodeState();
}

class _AgentTimelineNodeState extends State<AgentTimelineNode>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: AppMotion.ambientSlow,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(AgentTimelineNode oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.running != widget.running) _sync();
  }

  void _sync() => AppMotion.syncRepeating(
    context,
    _pulse,
    active: widget.running,
    reverse: true,
    restingValue: 0,
  );

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final square = DecoratedBox(
      decoration: BoxDecoration(
        color: widget.color,
        borderRadius: BorderRadius.circular(AppPixel.radiusMedium),
      ),
      child: const SizedBox.square(dimension: 7),
    );
    if (!widget.running || AppMotion.reduce(context)) {
      return SizedBox.square(dimension: 18, child: Center(child: square));
    }
    return RepaintBoundary(
      child: SizedBox.square(
        dimension: 18,
        child: AnimatedBuilder(
          animation: _pulse,
          child: square,
          builder: (context, child) => Stack(
            alignment: Alignment.center,
            children: [
              Opacity(
                opacity: (1 - _pulse.value) * 0.3,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: widget.color,
                    borderRadius: BorderRadius.circular(AppPixel.radiusMedium),
                  ),
                  child: SizedBox.square(dimension: 7 + _pulse.value * 8),
                ),
              ),
              child!,
            ],
          ),
        ),
      ),
    );
  }
}
