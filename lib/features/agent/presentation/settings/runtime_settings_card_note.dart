// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// Supporting copy placed inside a settings card, so it sits on the opaque
/// panel instead of the atmospheric canvas.
class RuntimeSettingsCardNote extends StatelessWidget {
  /// Creates a note. [divider] draws the row hairline under it, for a note
  /// that leads a list of rows.
  const RuntimeSettingsCardNote(this.text, {super.key, this.divider = false});

  /// The note text.
  final String text;

  /// Whether a hairline separates the note from the rows below.
  final bool divider;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: divider
            ? Border(bottom: BorderSide(color: chroma.borderSubtle))
            : null,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.m,
        ),
        child: Text(
          text,
          style: AppTypography.supporting.copyWith(color: chroma.textTertiary),
        ),
      ),
    );
  }
}
