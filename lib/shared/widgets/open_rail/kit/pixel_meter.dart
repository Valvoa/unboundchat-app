// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';

/// A short segmented bar for autonomy or budget levels.
class SegmentMeter extends StatelessWidget {
  const SegmentMeter({
    required this.filled,
    this.segments = 3,
    this.height = 6,
    this.semanticLabel,
    this.fillColor,
    super.key,
  }) : assert(segments > 0);

  final int filled;
  final int segments;
  final double height;

  /// Name of the value for screen readers.
  final String? semanticLabel;

  /// Optional token colour for a highlighted meter state.
  final Color? fillColor;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Semantics(
      label: semanticLabel,
      value: '${filled.clamp(0, segments)} / $segments',
      child: ExcludeSemantics(
        child: Row(
          children: [
            for (var i = 0; i < segments; i++) ...[
              if (i > 0) const SizedBox(width: 4),
              Expanded(
                child: AnimatedContainer(
                  duration: AppMotion.accessible(context, AppMotion.med),
                  curve: AppMotion.easeOut,
                  height: height,
                  decoration: BoxDecoration(
                    color: i < filled ? fillColor ?? c.accent : c.surfaceRaised,
                    borderRadius: BorderRadius.circular(AppPixel.radiusMedium),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
