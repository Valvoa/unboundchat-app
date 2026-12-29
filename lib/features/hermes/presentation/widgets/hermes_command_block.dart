// SPDX-License-Identifier: MIT
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// A labelled, selectable shell command with a Copy action. Used wherever the
/// app asks the owner to run something on their server.
class HermesCommandBlock extends StatelessWidget {
  const HermesCommandBlock({
    super.key,
    required this.label,
    required this.command,
    required this.copyLabel,
    this.onCopy,
    this.semanticValue,
    this.copySemanticLabel,
    this.horizontalScroll = false,
    this.responsiveHeader = false,
    this.ltrCommand = false,
  });

  final String label;
  final String command;
  final String copyLabel;

  /// Without a callback the block shows no Copy button.
  final VoidCallback? onCopy;
  final String? semanticValue;
  final String? copySemanticLabel;
  final bool horizontalScroll;

  /// Moves Copy under the label when the two do not fit side by side.
  final bool responsiveHeader;

  /// Draws the command left to right in every language, at the starting edge.
  final bool ltrCommand;

  @override
  Widget build(BuildContext context) {
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final commandText = SelectableText(
      command,
      maxLines: horizontalScroll ? 1 : null,
      textDirection: ltrCommand ? TextDirection.ltr : null,
      textAlign: ltrCommand && rtl ? TextAlign.right : null,
      style: AppTypography.mono.copyWith(
        color: context.chroma.textPrimary,
        height: 1.5,
      ),
    );
    return Semantics(
      container: true,
      label: label,
      value: semanticValue,
      child: Container(
        padding: const EdgeInsets.all(AppSpacing.m),
        decoration: BoxDecoration(
          color: context.chroma.surfaceRaised,
          borderRadius: AppRadius.rS,
          border: Border.all(color: context.chroma.borderSubtle),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(context),
            if (horizontalScroll)
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: commandText,
              )
            else
              commandText,
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final title = Text(
      label,
      style: AppTypography.compactLabel.copyWith(
        color: context.chroma.textSecondary,
      ),
    );
    if (onCopy == null) return title;
    final copy = Semantics(
      container: copySemanticLabel != null,
      onTap: copySemanticLabel == null ? null : onCopy,
      label: copySemanticLabel,
      excludeSemantics: copySemanticLabel != null,
      button: true,
      child: TextButton.icon(
        onPressed: onCopy,
        icon: const Icon(AppIcons.copy, size: 16),
        label: Text(copyLabel),
        // Standard density keeps the 44-px target on desktop too,
        // where compact density would shave it to 40.
        style: TextButton.styleFrom(
          minimumSize: const Size(44, 44),
          visualDensity: VisualDensity.standard,
        ),
      ),
    );
    final row = Row(
      children: [
        Expanded(child: title),
        copy,
      ],
    );
    if (!responsiveHeader) return row;
    return LayoutBuilder(
      builder: (context, constraints) =>
          _fitsSideBySide(context, constraints.maxWidth)
          ? row
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                title,
                Align(alignment: AlignmentDirectional.centerEnd, child: copy),
              ],
            ),
    );
  }

  /// Whether the label keeps its words whole in at most three lines beside
  /// Copy.
  bool _fitsSideBySide(BuildContext context, double maxWidth) {
    final copy = hermesTextPainter(
      context,
      copyLabel,
      Theme.of(context).textTheme.labelLarge!,
    )..layout();
    // Icon, gap and padding of [TextButton.icon]: 16 + 8 + 28 at the normal
    // text size, shrinking to 16 + 4 + 8 at double size.
    final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final chrome = lerpDouble(52, 28, (scale - 1).clamp(0.0, 1.0))!;
    final copyWidth = math.max(44, chrome + copy.width.ceil());
    copy.dispose();

    final room = math.max(0.0, maxWidth - copyWidth);
    final title = hermesTextPainter(context, label, AppTypography.compactLabel)
      ..layout(maxWidth: room);
    final fits =
        title.minIntrinsicWidth <= room &&
        title.computeLineMetrics().length <= 3;
    title.dispose();
    return fits;
  }
}

/// Measures [text] the way a [Text] with [style] renders it in [context]. The
/// caller lays it out and disposes it.
TextPainter hermesTextPainter(
  BuildContext context,
  String text,
  TextStyle style,
) {
  final inherited = DefaultTextStyle.of(context).style.merge(style);
  return TextPainter(
    text: TextSpan(
      text: text,
      style: MediaQuery.boldTextOf(context)
          ? inherited.copyWith(fontWeight: FontWeight.bold)
          : inherited,
    ),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    locale: Localizations.localeOf(context),
  );
}
