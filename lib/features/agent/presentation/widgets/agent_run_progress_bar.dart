// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';

/// How the run header communicates progress.
///
/// A plan gives a real denominator, so its done/total fraction is the only
/// determinate signal. Without a plan the run length is unknown: a live run
/// shows an indeterminate bar and a terminal run shows none. Recorded step
/// counts are deliberately not used — they grow with the run and would hover
/// near "full" for the whole run.
sealed class AgentRunProgressMode {
  const AgentRunProgressMode();

  static AgentRunProgressMode resolve({
    required int? planDone,
    required int? planTotal,
    required bool live,
  }) {
    if (planTotal != null && planTotal > 0 && planDone != null) {
      return AgentRunPlanProgress(
        done: planDone.clamp(0, planTotal),
        total: planTotal,
      );
    }
    return live
        ? const AgentRunIndeterminateProgress()
        : const AgentRunNoProgress();
  }
}

final class AgentRunPlanProgress extends AgentRunProgressMode {
  const AgentRunPlanProgress({required this.done, required this.total});

  final int done;
  final int total;

  double get fraction => total <= 0 ? 0 : done / total;
}

final class AgentRunIndeterminateProgress extends AgentRunProgressMode {
  const AgentRunIndeterminateProgress();
}

final class AgentRunNoProgress extends AgentRunProgressMode {
  const AgentRunNoProgress();
}

/// Thin run-progress track for the run header.
class AgentRunProgressBar extends StatelessWidget {
  const AgentRunProgressBar({
    super.key,
    required this.mode,
    required this.color,
    required this.semanticsLabel,
  });

  final AgentRunProgressMode mode;
  final Color color;
  final String semanticsLabel;

  static const double _height = 4;

  @override
  Widget build(BuildContext context) {
    final mode = this.mode;
    final Widget fill;
    final String? value;
    switch (mode) {
      case AgentRunNoProgress():
        return const SizedBox.shrink();
      case AgentRunPlanProgress():
        value = '${(mode.fraction * 100).round()}%';
        fill = FractionallySizedBox(
          key: const ValueKey('agent-run-progress-plan'),
          alignment: AlignmentDirectional.centerStart,
          widthFactor: mode.fraction,
          child: ColoredBox(color: color),
        );
      case AgentRunIndeterminateProgress():
        value = null;
        fill = _IndeterminateFill(color: color);
    }
    return Semantics(
      label: semanticsLabel,
      value: value,
      child: ClipRRect(
        borderRadius: AppRadius.rPill,
        child: SizedBox(
          height: _height,
          width: double.infinity,
          child: Stack(
            fit: StackFit.expand,
            children: [
              ColoredBox(color: context.chroma.surfaceRaised),
              fill,
            ],
          ),
        ),
      ),
    );
  }
}

/// Sliding segment while motion is allowed; a static full-width tint when
/// reduced motion is requested, so "working, length unknown" stays visible
/// without movement and never reads as a percentage.
class _IndeterminateFill extends StatefulWidget {
  const _IndeterminateFill({required this.color});

  final Color color;

  @override
  State<_IndeterminateFill> createState() => _IndeterminateFillState();
}

class _IndeterminateFillState extends State<_IndeterminateFill>
    with SingleTickerProviderStateMixin {
  static const double _segment = 0.32;

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AppMotion.ambientSlow,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncRepeating(context, _controller, active: true);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (AppMotion.reduce(context)) {
      return ColoredBox(
        key: const ValueKey('agent-run-progress-static'),
        color: widget.color.withValues(alpha: 0.4),
      );
    }
    return LayoutBuilder(
      key: const ValueKey('agent-run-progress-indeterminate'),
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final segmentWidth = width * _segment;
        return AnimatedBuilder(
          animation: _controller,
          builder: (context, child) {
            final t = AppMotion.easeInOut.transform(_controller.value);
            final start = -segmentWidth + (width + segmentWidth) * t;
            return Stack(
              children: [
                PositionedDirectional(
                  start: start,
                  top: 0,
                  bottom: 0,
                  width: segmentWidth,
                  child: child!,
                ),
              ],
            );
          },
          child: ColoredBox(color: widget.color),
        );
      },
    );
  }
}
