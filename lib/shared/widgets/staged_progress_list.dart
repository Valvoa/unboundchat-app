// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/motion.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';

enum StagedProgressStatus { pending, active, complete }

/// One user-facing stage of a long-running, known stage sequence.
@immutable
final class StagedProgressStep {
  const StagedProgressStep({required this.label, required this.status});

  final String label;
  final StagedProgressStatus status;
}

/// Checklist of a known stage sequence: finished stages carry a check, the
/// running stage is emphasised, and later stages stay muted.
///
/// The running stage is a static marker rather than a spinner so the list
/// reads the same with reduced motion; callers pair it with their own
/// determinate indicator when they have one.
class StagedProgressList extends StatelessWidget {
  const StagedProgressList({super.key, required this.steps});

  final List<StagedProgressStep> steps;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var index = 0; index < steps.length; index++) ...[
          if (index > 0) const SizedBox(height: AppSpacing.s),
          _StagedProgressRow(
            key: ValueKey('staged-progress-step-$index'),
            step: steps[index],
          ),
        ],
      ],
    );
  }
}

class _StagedProgressRow extends StatelessWidget {
  const _StagedProgressRow({super.key, required this.step});

  final StagedProgressStep step;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final l10n = AppLocalizations.of(context);
    final (
      icon,
      iconColor,
      textColor,
      weight,
      statusLabel,
    ) = switch (step.status) {
      StagedProgressStatus.complete => (
        AppIcons.checkCircle,
        chroma.success,
        chroma.textSecondary,
        FontWeight.w500,
        l10n?.stagedProgressStepDone,
      ),
      StagedProgressStatus.active => (
        AppIcons.radioButtonChecked,
        chroma.accent,
        chroma.textPrimary,
        FontWeight.w600,
        l10n?.stagedProgressStepInProgress,
      ),
      StagedProgressStatus.pending => (
        AppIcons.radioButtonUnchecked,
        chroma.textDisabled,
        chroma.textTertiary,
        FontWeight.w500,
        l10n?.stagedProgressStepWaiting,
      ),
    };
    return Semantics(
      container: true,
      excludeSemantics: true,
      label: statusLabel == null ? step.label : '${step.label}, $statusLabel',
      child: Row(
        children: [
          AnimatedSwitcher(
            duration: AppMotion.accessible(context, AppMotion.fast),
            child: Icon(
              icon,
              key: ValueKey(step.status),
              size: 18,
              color: iconColor,
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              step.label,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13.5,
                fontWeight: weight,
                color: textColor,
                height: 1.3,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
