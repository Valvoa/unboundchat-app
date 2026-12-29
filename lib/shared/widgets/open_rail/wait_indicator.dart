// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/open_rail_tokens.dart';
import '../../../core/config/typography.dart';

/// Three hopping square pixels for a waiting state.
class PixelHopIndicator extends StatefulWidget {
  /// Optional visible and semantic [label] follows the pixels.
  const PixelHopIndicator({this.label, this.scale = 1, super.key});

  final String? label;
  final double scale;

  @override
  State<PixelHopIndicator> createState() => _PixelHopIndicatorState();
}

class _PixelHopIndicatorState extends State<PixelHopIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _hop = AnimationController(
    vsync: this,
    duration: AppMotionFx.waitHop,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncRepeating(
      context,
      _hop,
      active:
          TickerMode.valuesOf(context).enabled &&
          AppMotionFx.ambientLoopsEnabled,
    );
  }

  @override
  void dispose() {
    _hop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final scale = widget.scale;
    return Semantics(
      label: widget.label,
      child: ExcludeSemantics(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedBuilder(
              animation: _hop,
              builder: (context, _) => SizedBox(
                width: 19 * scale,
                height: 16 * scale,
                child: Stack(
                  children: [
                    for (var i = 0; i < 3; i++)
                      PositionedDirectional(
                        start: [0.0, 8, 14][i] * scale + _offset(i).dx * scale,
                        bottom: [0.0, 5, 10][i] * scale - _offset(i).dy * scale,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: chroma.accent.withValues(
                              alpha: [1.0, .8, .6][i],
                            ),
                            borderRadius: BorderRadius.circular(
                              AppPixel.radiusFor([6.0, 4, 3][i] * scale),
                            ),
                          ),
                          child: SizedBox.square(
                            dimension: [6.0, 4, 3][i] * scale,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (widget.label case final label?) ...[
              SizedBox(width: 10 * scale),
              Text(
                label,
                style: AppTypography.settingsTitle.copyWith(
                  fontSize: 13,
                  fontWeight: FontWeight.w400,
                  fontStyle: FontStyle.italic,
                  color: chroma.textTertiary,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Offset _offset(int index) {
    if (AppMotion.reduce(context)) return Offset.zero;
    final phase =
        (_hop.value -
            index *
                AppMotionFx.waitHopStagger.inMilliseconds /
                AppMotionFx.waitHop.inMilliseconds) %
        1;
    final amount = math.sin(math.pi * phase).clamp(0.0, 1.0);
    return Offset(2 * amount, -5 * amount);
  }
}
