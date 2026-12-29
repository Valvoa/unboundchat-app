// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/open_rail/open_rail_switch.dart';
import '../../../subscription/presentation/widgets/subscription_widgets.dart'
    show FeatureTint;
import 'package:unboundchat/core/config/app_chroma.dart';
import 'settings_row.dart' show SettingsIconTile;

/// Toggle variant of [SettingsRow]: tap anywhere to flip the value.
///
/// Same row layout as [SettingsRow], with a trailing [OpenRailSwitch].
/// The outer settings-row interaction owns taps and hover feedback.
class SettingsToggleRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;

  /// Optional line limit; null keeps explanatory copy readable at large scales.
  final int? subtitleMaxLines;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final FeatureTint iconTint;
  final Color? iconColor;

  /// Optional widget rendered between the body and the switch (e.g. a
  /// premium-feature lock icon).
  final Widget? leadingTrailing;

  const SettingsToggleRow({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.subtitleMaxLines = 2,
    required this.value,
    required this.onChanged,
    this.iconTint = FeatureTint.neutral,
    this.iconColor,
    this.leadingTrailing,
  });

  @override
  Widget build(BuildContext context) {
    final disabled = onChanged == null;
    return Semantics(
      toggled: value,
      child: Interactive(
        style: InteractiveStyle.settingsRow,
        onTap: disabled ? null : () => onChanged!(!value),
        semanticLabel: title,
        builder: (context, state, _) => Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SettingsIconTile(
              icon: icon,
              tint: iconTint,
              iconColor: iconColor,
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
                    style: AppTypography.settingsTitle.copyWith(
                      color: context.chroma.textPrimary,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 1),
                    Text(
                      subtitle!,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        color: context.chroma.textTertiary,
                        height: 1.4,
                      ),
                      maxLines: subtitleMaxLines,
                      overflow: subtitleMaxLines == null
                          ? TextOverflow.clip
                          : TextOverflow.ellipsis,
                    ),
                  ],
                ],
              ),
            ),
            if (leadingTrailing != null) ...[
              const SizedBox(width: AppSpacing.s),
              leadingTrailing!,
            ],
            const SizedBox(width: AppSpacing.s),
            // IgnorePointer keeps the switch visually accurate but routes the
            // tap through Interactive so we get the row's hover rail + press.
            ExcludeFocus(
              child: ExcludeSemantics(
                child: IgnorePointer(
                  child: OpenRailSwitch(
                    value: value,
                    onChanged: disabled ? null : (_) {},
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
