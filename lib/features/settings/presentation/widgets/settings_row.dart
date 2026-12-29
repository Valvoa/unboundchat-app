// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../subscription/presentation/widgets/subscription_widgets.dart'
    show FeatureTint;
import 'package:unboundchat/core/config/app_chroma.dart';

/// A single settings row inside a [SettingsCard].
///
/// Shared semantic row contract:
/// - 16h × 12v padding (provided by `Interactive.settingsRow`).
/// - 32×32 leading icon tile (radius 10).
/// - Title uses primary ink; optional subtitle and trailing text use tertiary ink.
/// - Optional trailing chevron moves toward the inline end on hover.
/// - Hover adds a surface body and 3px accent rail; press lifts the surface.
class SettingsRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;

  /// Null lets disclosures remain readable at narrow widths and large text.
  final int? subtitleMaxLines;
  final bool middleEllipsisSubtitle;

  /// Optional small caption rendered to the left of the chevron
  /// (e.g. "On", "System", "Up to date").
  final String? rightText;

  /// Optional custom trailing widget. Replaces [rightText] when provided.
  /// Use for badges, status pills, or progress indicators.
  final Widget? trailing;

  /// Whether to render the trailing chevron. Hide for terminal rows
  /// (Delete-all, Version with no destination).
  final bool showChevron;

  /// Tint of the leading icon tile. Defaults to a neutral semantic surface.
  final FeatureTint iconTint;

  /// Override the leading icon's color (e.g. rose for danger rows).
  final Color? iconColor;

  /// Override the title's color (e.g. rose for danger rows).
  final Color? titleColor;

  /// Whether the row can be activated.
  final bool enabled;

  /// Uses the danger colour for the title and icon.
  final bool danger;

  final VoidCallback? onTap;
  final String? semanticLabel;

  const SettingsRow({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.subtitleMaxLines = 2,
    this.middleEllipsisSubtitle = false,
    this.rightText,
    this.trailing,
    this.showChevron = true,
    this.iconTint = FeatureTint.neutral,
    this.iconColor,
    this.titleColor,
    this.enabled = true,
    this.danger = false,
    this.onTap,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.settingsRow,
      enabled: enabled,
      onTap: onTap,
      semanticLabel: semanticLabel ?? title,
      builder: (context, state, _) => LayoutBuilder(
        builder: (context, constraints) => Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SettingsIconTile(
              icon: icon,
              tint: iconTint,
              iconColor: iconColor ?? (danger ? context.chroma.danger : null),
              hovered: state.hovered,
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.settingsTitle.copyWith(
                      color:
                          titleColor ??
                          (danger
                              ? context.chroma.danger
                              : context.chroma.textPrimary),
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 1),
                    Text(
                      middleEllipsisSubtitle
                          ? _middleEllipsis(
                              context,
                              subtitle!,
                              constraints.maxWidth -
                                  32 -
                                  AppSpacing.m -
                                  (showChevron ? 20 : 0),
                            )
                          : subtitle!,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        color: context.chroma.textTertiary,
                        height: 1.4,
                      ),
                      maxLines: subtitleMaxLines,
                      overflow: subtitleMaxLines == null
                          ? TextOverflow.visible
                          : TextOverflow.ellipsis,
                    ),
                  ],
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: AppSpacing.s),
              trailing!,
            ] else if (rightText != null) ...[
              const SizedBox(width: AppSpacing.s),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: constraints.maxWidth / 2),
                child: Text(
                  rightText!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.textTertiary,
                    height: 1.3,
                  ),
                ),
              ),
            ],
            if (showChevron) ...[
              const SizedBox(width: 6),
              AnimatedSlide(
                offset: Offset(
                  state.hovered
                      ? (Directionality.of(context) == TextDirection.rtl
                            ? -.2
                            : .2)
                      : 0,
                  0,
                ),
                duration: AppMotion.accessible(context, AppMotion.med),
                child: Transform.flip(
                  flipX: Directionality.of(context) == TextDirection.rtl,
                  child: Icon(
                    AppIcons.chevronRight,
                    size: 14,
                    color: context.chroma.textDisabled,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _middleEllipsis(BuildContext context, String text, double width) {
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    );
    const style = TextStyle(
      fontFamily: AppTypography.fontFamily,
      fontSize: 12,
      height: 1.4,
    );
    bool fits(String value) {
      painter.text = TextSpan(text: value, style: style);
      painter.layout();
      return painter.width <= width;
    }

    try {
      if (fits(text)) return text;
      final characters = text.characters;
      var low = 0;
      var high = characters.length;
      String candidate(int count) =>
          '${characters.take((count + 1) ~/ 2)}…'
          '${characters.skip(characters.length - count ~/ 2)}';
      while (low < high) {
        final mid = (low + high + 1) ~/ 2;
        if (fits(candidate(mid))) {
          low = mid;
        } else {
          high = mid - 1;
        }
      }
      return candidate(low);
    } finally {
      painter.dispose();
    }
  }
}

/// Shared settings icon tile with a direction-aware hover tilt.
class SettingsIconTile extends StatelessWidget {
  final IconData icon;
  final FeatureTint tint;
  final Color? iconColor;
  final bool hovered;

  const SettingsIconTile({
    super.key,
    required this.icon,
    required this.tint,
    this.iconColor,
    required this.hovered,
  });

  @override
  Widget build(BuildContext context) {
    final ink = switch (tint) {
      FeatureTint.neutral => context.chroma.textSecondary,
      FeatureTint.primary => context.chroma.accentInk,
      FeatureTint.teal => context.chroma.success,
      FeatureTint.amber => context.chroma.warning,
    };
    return TweenAnimationBuilder<double>(
      tween: Tween(end: hovered && !AppMotion.reduce(context) ? 1 : 0),
      duration: AppMotion.accessible(context, AppMotion.med),
      curve: AppMotion.easeSpring,
      builder: (context, t, child) => Transform.rotate(
        angle:
            (Directionality.of(context) == TextDirection.rtl
                ? .10472
                : -.10472) *
            t,
        child: Transform.scale(scale: 1 + .06 * t, child: child),
      ),
      child: Container(
        width: 32,
        height: 32,
        decoration: BoxDecoration(
          color: context.chroma.surfaceRaised,
          borderRadius: BorderRadius.circular(AppRadius.tile),
          border: Border.all(color: context.chroma.borderSubtle, width: 1),
        ),
        alignment: Alignment.center,
        child: Icon(
          icon,
          size: 16,
          color: iconColor ?? (hovered ? context.chroma.accentInk : ink),
        ),
      ),
    );
  }
}
