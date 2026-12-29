// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// Compact keyboard-shortcut hint.
class KbdBadge extends StatelessWidget {
  const KbdBadge(this.label, {super.key});

  final String label;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      border: Border.all(color: context.chroma.borderSubtle),
      borderRadius: AppRadius.rXS,
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      child: Text(
        label,
        style: AppTypography.tagMono.copyWith(
          color: context.chroma.textDisabled,
        ),
      ),
    ),
  );
}
