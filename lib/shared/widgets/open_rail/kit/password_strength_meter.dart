// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';

/// The four independent rules displayed by [PasswordStrengthMeter].
int passwordStrengthCriteriaMet(String password) => [
  password.length >= 8,
  RegExp(r'[A-Z]').hasMatch(password),
  RegExp(r'\d').hasMatch(password),
  RegExp(r'[^A-Za-z0-9]').hasMatch(password),
].where((met) => met).length;

/// Four small bars showing how many password rules are met.
class PasswordStrengthMeter extends StatelessWidget {
  const PasswordStrengthMeter({
    required this.criteriaMet,
    this.semanticLabel,
    super.key,
  });

  final int criteriaMet;

  /// Name of the value for screen readers.
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final count = criteriaMet.clamp(0, 4);
    final tone = count <= 1
        ? c.danger
        : count == 2
        ? c.warning
        : c.success;
    return Semantics(
      label: semanticLabel,
      value: '$count / 4',
      child: ExcludeSemantics(
        child: Row(
          children: [
            for (var i = 0; i < 4; i++) ...[
              if (i > 0) const SizedBox(width: 4),
              Expanded(
                child: AnimatedContainer(
                  duration: AppMotion.accessible(context, AppMotion.med),
                  height: 4,
                  decoration: BoxDecoration(
                    color: i < count ? tone : c.surfaceRaised,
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
