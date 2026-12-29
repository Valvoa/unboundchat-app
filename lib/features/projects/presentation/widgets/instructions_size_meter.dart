// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../providers/runtime_project_providers.dart';

/// How much of the 20,000-character instruction budget a text uses, as an
/// Open Rail row of square cells. Past the cap the cells turn to the warning
/// tone and a line says what the agent does.
class InstructionsSizeMeter extends StatelessWidget {
  /// Creates a meter for [characters].
  const InstructionsSizeMeter({super.key, required this.characters});

  /// Characters in the instructions.
  final int characters;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final locale = Localizations.localeOf(context).toString();
    final number = NumberFormat.decimalPattern(locale);
    final over = characters > runtimeProjectInstructionsCap;
    final fraction = (characters / runtimeProjectInstructionsCap).clamp(
      0.0,
      1.0,
    );
    final tone = over ? chroma.warning : chroma.accent;
    final label = l10n.runtimeProjectsInstructionsSize(
      number.format(characters),
      number.format(runtimeProjectInstructionsCap),
    );
    return Semantics(
      label: label,
      value: '${(fraction * 100).round()}%',
      excludeSemantics: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: AppTypography.metaMono.copyWith(
                    color: over ? chroma.warning : chroma.textTertiary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _PixelBar(fraction: fraction, color: tone),
          if (over) ...[
            const SizedBox(height: AppSpacing.s),
            Text(
              l10n.runtimeProjectsInstructionsOverCap,
              style: AppTypography.supporting.copyWith(color: chroma.warning),
            ),
          ],
        ],
      ),
    );
  }
}

/// Open Rail pixel progress: [_cells] squares with 3 px gaps; the lit ones
/// take [color].
class _PixelBar extends StatelessWidget {
  const _PixelBar({required this.fraction, required this.color});

  static const _cells = 32;
  static const _gap = 3.0;

  final double fraction;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final lit = fraction <= 0 ? 0 : (fraction * _cells).ceil().clamp(1, _cells);
    return LayoutBuilder(
      builder: (context, constraints) {
        final cell = ((constraints.maxWidth - _gap * (_cells - 1)) / _cells)
            .clamp(2.0, 10.0);
        return Row(
          children: [
            for (var i = 0; i < _cells; i++) ...[
              if (i > 0) const SizedBox(width: _gap),
              Expanded(
                child: AnimatedContainer(
                  duration: AppMotion.accessible(context, AppMotion.fast),
                  curve: AppMotion.easeOut,
                  height: cell,
                  decoration: BoxDecoration(
                    color: i < lit ? color : chroma.surfaceInteractive,
                    borderRadius: BorderRadius.circular(AppPixel.radiusMedium),
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}
