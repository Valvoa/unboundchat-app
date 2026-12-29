// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart' show NumberFormat;
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/motion.dart';

/// Tappable square step marks; the current one stretches to a short rail.
class OnboardingPageIndicator extends StatelessWidget {
  final int totalSteps;
  final int currentStep;
  final ValueChanged<int>? onStepTap;

  /// Centres the marks inside the 44 px hit box (narrow layout, which centres
  /// the indicator); the wide layout keeps them start-aligned.
  final bool centerMarks;

  const OnboardingPageIndicator({
    super.key,
    required this.totalSteps,
    required this.currentStep,
    this.onStepTap,
    this.centerMarks = false,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final digits = NumberFormat(
      '00',
      Localizations.localeOf(context).toLanguageTag(),
    );
    final widths = [
      for (var index = 0; index < totalSteps; index++)
        index == currentStep - 1 ? 22.0 : 6.0,
    ];
    final visualWidth =
        widths.fold<double>(0, (sum, width) => sum + width) + 6.0 * totalSteps;
    final hitWidth = math.max(44.0, visualWidth);
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final value = l10n.onboardingPagePosition(
      digits.format(currentStep),
      digits.format(totalSteps),
    );

    void selectNearest(TapUpDetails details) {
      var x = details.localPosition.dx;
      if (rtl) x = hitWidth - x;
      if (centerMarks) x -= (hitWidth - visualWidth) / 2;
      var center = 0.0;
      var nearest = 0;
      var distance = double.infinity;
      for (var index = 0; index < totalSteps; index++) {
        final candidate = center + 3 + widths[index] / 2;
        final delta = (x - candidate).abs();
        if (delta < distance) {
          distance = delta;
          nearest = index;
        }
        center += widths[index] + 6;
      }
      onStepTap?.call(nearest);
    }

    return Semantics(
      slider: onStepTap != null,
      value: value,
      increasedValue: l10n.onboardingPagePosition(
        digits.format(math.min(currentStep + 1, totalSteps)),
        digits.format(totalSteps),
      ),
      decreasedValue: l10n.onboardingPagePosition(
        digits.format(math.max(currentStep - 1, 1)),
        digits.format(totalSteps),
      ),
      onIncrease: onStepTap == null || currentStep >= totalSteps
          ? null
          : () => onStepTap!(currentStep),
      onDecrease: onStepTap == null || currentStep <= 1
          ? null
          : () => onStepTap!(currentStep - 2),
      child: ExcludeSemantics(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: onStepTap == null ? null : selectNearest,
          child: SizedBox(
            width: hitWidth,
            height: 44,
            child: Align(
              alignment: centerMarks
                  ? AlignmentDirectional.center
                  : AlignmentDirectional.centerStart,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var index = 0; index < totalSteps; index++) ...[
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      child: AnimatedContainer(
                        key: ValueKey('onboarding_progress_segment_$index'),
                        duration: AppMotion.accessible(context, AppMotion.slow),
                        curve: AppMotion.easeSpring,
                        width: widths[index],
                        height: 6,
                        decoration: BoxDecoration(
                          color: index == currentStep - 1
                              ? context.chroma.accent
                              : context.chroma.borderStrong,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
