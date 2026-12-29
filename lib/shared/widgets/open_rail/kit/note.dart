// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// Open Rail page note (`.u-note`): a short unboxed paragraph in tertiary
/// ink that introduces a page or explains the section above it.
class OpenRailNote extends StatelessWidget {
  /// Creates a note showing [text].
  const OpenRailNote(
    this.text, {
    this.padding = const EdgeInsetsDirectional.fromSTEB(
      AppSpacing.l,
      0,
      AppSpacing.l,
      AppSpacing.m,
    ),
    super.key,
  });

  /// The explanation.
  final String text;

  /// Outer padding; the default lines the text up with settings cards.
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => Padding(
    padding: padding,
    child: Text(
      text,
      style: AppTypography.note.copyWith(color: context.chroma.textTertiary),
    ),
  );
}
