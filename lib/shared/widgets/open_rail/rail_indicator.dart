// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/open_rail_tokens.dart';

/// Start-edge rail that grows when an item becomes active.
class RailIndicator extends StatefulWidget {
  /// Place inside a [Stack] around the selected item.
  const RailIndicator({
    required this.active,
    this.inset = AppRail.inset,
    this.start = 0,
    this.roundAllCorners = false,
    this.spark = false,
    this.color,
    super.key,
  });

  final bool active;
  final double inset;
  final double start;
  final bool roundAllCorners;
  final bool spark;
  final Color? color;

  @override
  State<RailIndicator> createState() => _RailIndicatorState();
}

class _RailIndicatorState extends State<RailIndicator>
    with TickerProviderStateMixin {
  late final AnimationController _grow = AnimationController(
    vsync: this,
    duration: AppMotion.slow,
    value: widget.active ? 1 : 0,
  );
  late final AnimationController _spark = AnimationController(
    vsync: this,
    duration: AppMotionFx.railSparkDelay + AppMotionFx.railSpark,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGrow();
    if (AppMotion.reduce(context)) _spark.stop();
  }

  @override
  void didUpdateWidget(RailIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncGrow();
    if (!oldWidget.active &&
        widget.active &&
        widget.spark &&
        !AppMotion.reduce(context)) {
      _spark.forward(from: 0);
    }
  }

  void _syncGrow() {
    if (widget.active) {
      AppMotion.syncToggle(context, _grow, active: true);
    } else {
      _grow.stop();
      _grow.value = 0;
    }
  }

  @override
  void dispose() {
    _grow.dispose();
    _spark.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.color ?? context.chroma.accent;
    return PositionedDirectional(
      start: widget.start,
      top: widget.inset,
      bottom: widget.inset,
      width: AppRail.width,
      child: IgnorePointer(
        child: AnimatedBuilder(
          animation: Listenable.merge([_grow, _spark]),
          builder: (context, _) {
            final railT = AppMotion.easeSpring.transform(_grow.value);
            final sparkT =
                ((_spark.value * _spark.duration!.inMilliseconds -
                            AppMotionFx.railSparkDelay.inMilliseconds) /
                        AppMotionFx.railSpark.inMilliseconds)
                    .clamp(0.0, 1.0);
            return Stack(
              clipBehavior: Clip.none,
              children: [
                Transform(
                  alignment: Alignment.center,
                  transform: Matrix4.diagonal3Values(1, railT, 1),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: color,
                      borderRadius: widget.roundAllCorners
                          ? BorderRadius.circular(AppRail.width)
                          : const BorderRadiusDirectional.horizontal(
                              end: Radius.circular(AppRail.width),
                            ),
                    ),
                    child: const SizedBox.expand(),
                  ),
                ),
                if (_spark.isAnimating && sparkT > 0)
                  PositionedDirectional(
                    key: const ValueKey('openRailRailSpark'),
                    start: AppRail.sparkTravel.dx * sparkT,
                    top:
                        AppRail.sparkStartTop -
                        widget.inset +
                        AppRail.sparkTravel.dy * sparkT,
                    width: AppRail.sparkSize,
                    height: AppRail.sparkSize,
                    child: ColoredBox(
                      color: color.withValues(alpha: 1 - sparkT),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}
