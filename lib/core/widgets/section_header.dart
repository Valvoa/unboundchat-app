// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../config/spacing.dart';
import '../config/typography.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Uppercase muted caption used to label a stack of rows.
///
/// Uses semantic badge type and tertiary ink above grouped surfaces.
class SectionHeader extends StatelessWidget {
  final String label;
  const SectionHeader({super.key, required this.label});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        18,
        AppSpacing.l,
        AppSpacing.s,
      ),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: Text(
          label.toUpperCase(),
          style: AppTypography.sectionHeader.copyWith(
            color: context.chroma.textTertiary,
          ),
        ),
      ),
    );
  }
}
