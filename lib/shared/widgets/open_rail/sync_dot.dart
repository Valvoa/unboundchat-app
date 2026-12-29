// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/open_rail_tokens.dart';

/// Small square status mark with an optional calm pulse.
class SyncDot extends StatefulWidget {
  /// Creates a sync status mark.
  const SyncDot({this.color, this.pulsing = true, super.key});

  final Color? color;
  final bool pulsing;

  @override
  State<SyncDot> createState() => _SyncDotState();
}

class _SyncDotState extends State<SyncDot> with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: AppMotionFx.syncDot,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncRepeating(
      context,
      _pulse,
      active:
          widget.pulsing &&
          AppMotionFx.ambientLoopsEnabled &&
          TickerMode.valuesOf(context).enabled,
      restingValue: 1,
    );
  }

  @override
  void didUpdateWidget(SyncDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    AppMotion.syncRepeating(
      context,
      _pulse,
      active:
          widget.pulsing &&
          AppMotionFx.ambientLoopsEnabled &&
          TickerMode.valuesOf(context).enabled,
      restingValue: 1,
    );
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _pulse,
    builder: (context, _) => Opacity(
      opacity:
          AppMotion.reduce(context) ||
              !widget.pulsing ||
              !AppMotionFx.ambientLoopsEnabled
          ? 1
          : .35 + .65 * (.5 + .5 * math.cos(2 * math.pi * _pulse.value)),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: widget.color ?? context.chroma.success,
          borderRadius: BorderRadius.circular(AppPixel.radiusMedium),
        ),
        child: const SizedBox.square(dimension: 6),
      ),
    ),
  );
}
