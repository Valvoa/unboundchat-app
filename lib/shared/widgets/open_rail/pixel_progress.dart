// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/open_rail_tokens.dart';

/// Progress displayed as a row of square cells.
class PixelProgress extends StatelessWidget {
  /// [value] is clamped into the range 0–1.
  const PixelProgress({
    required this.value,
    this.cells = 24,
    this.semanticLabel,
    super.key,
  });

  final double value;
  final int cells;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final progress = value.clamp(0.0, 1.0);
    final chroma = context.chroma;
    return Semantics(
      label: semanticLabel,
      value: '${(progress * 100).round()}%',
      child: ExcludeSemantics(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.hasBoundedWidth
                ? constraints.maxWidth
                : cells * 6.0 + (cells - 1) * 3.0;
            final cell = ((width - 3 * (cells - 1)) / cells).clamp(
              0.0,
              double.infinity,
            );
            return SizedBox(
              width: width,
              height: cell * 1.08,
              child: Row(
                children: [
                  for (var i = 0; i < cells; i++) ...[
                    if (i > 0) const SizedBox(width: 3),
                    AnimatedScale(
                      scale: i < (progress * cells).round() ? 1.08 : 1,
                      duration: AppMotion.accessible(context, AppMotion.med),
                      curve: AppMotion.easeSpring,
                      child: AnimatedContainer(
                        duration: AppMotion.accessible(context, AppMotion.fast),
                        width: cell,
                        height: cell,
                        decoration: BoxDecoration(
                          color: i < (progress * cells).round()
                              ? chroma.accent
                              : chroma.surfaceRaised,
                          borderRadius: BorderRadius.circular(
                            AppPixel.radiusMedium,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
