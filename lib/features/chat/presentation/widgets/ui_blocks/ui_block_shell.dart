// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';

/// Approved answer card with an optional semantic tone for practical notes.
class UiBlockShell extends StatelessWidget {
  const UiBlockShell({
    super.key,
    this.title,
    this.kicker,
    this.trailing,
    this.backgroundColor,
    this.borderColor,
    this.borderRadius,
    this.padding = contentPadding,
    required this.child,
  }) : assert(kicker == null || trailing == null);

  final String? title;
  final String? kicker;
  final Color? backgroundColor;
  final Color? borderColor;
  final BorderRadiusGeometry? borderRadius;

  /// For controls such as a recipe's portion picker, in place of a text kicker.
  final Widget? trailing;

  /// Media blocks can use zero and apply [contentPadding] to their text only.
  final EdgeInsetsGeometry padding;
  final Widget child;

  // The approved answer-card inset sits between the 12 and 16 spacing tokens.
  static const horizontalInset = (AppSpacing.m + AppSpacing.l) / 2;
  static const contentPadding = EdgeInsetsDirectional.fromSTEB(
    horizontalInset,
    AppSpacing.m,
    horizontalInset,
    horizontalInset,
  );

  @override
  Widget build(BuildContext context) => Material(
    color: backgroundColor ?? context.chroma.surface,
    shape: RoundedRectangleBorder(
      side: BorderSide(color: borderColor ?? context.chroma.borderSubtle),
      borderRadius: borderRadius ?? AppRadius.rM,
    ),
    clipBehavior: Clip.antiAlias,
    child: SizedBox(
      width: double.infinity,
      child: DefaultTextStyle(
        style: AppTypography.chatBody.copyWith(
          color: context.chroma.textPrimary,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (title != null || kicker != null || trailing != null)
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(
                  horizontalInset,
                  AppSpacing.m,
                  horizontalInset,
                  0,
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) => Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: title == null
                            ? const SizedBox.shrink()
                            : Semantics(
                                header: true,
                                child: Text(
                                  title!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppTypography.rowTitle.copyWith(
                                    color: context.chroma.textPrimary,
                                  ),
                                ),
                              ),
                      ),
                      if (kicker != null || trailing != null) ...[
                        const SizedBox(width: AppSpacing.s),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: constraints.maxWidth / 2,
                          ),
                          child:
                              trailing ??
                              Text(
                                uiBlockKickerText(kicker!),
                                textAlign: TextAlign.end,
                                style: AppTypography.tagMono.copyWith(
                                  color: context.chroma.textTertiary,
                                ),
                              ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            Padding(padding: padding, child: child),
          ],
        ),
      ),
    ),
  );
}

/// Label kickers ("Trip notes", "AEMET") read as uppercase mono, but a kicker
/// that carries a value ("≈ 7 h", "2 / 5", "30 min") keeps its case so units
/// stay correct.
String uiBlockKickerText(String kicker) =>
    kicker.contains(RegExp(r'\d')) ? kicker : kicker.toUpperCase();
