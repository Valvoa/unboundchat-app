// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/elevation.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// Selectable compact action used for filters and choices.
class PillChip extends StatefulWidget {
  const PillChip({
    required this.label,
    this.icon,
    this.on = false,
    this.onTap,
    this.badge,
    super.key,
  });

  final String label;
  final IconData? icon;
  final bool on;
  final VoidCallback? onTap;
  final Widget? badge;

  @override
  State<PillChip> createState() => _PillChipState();
}

class _PillChipState extends State<PillChip> {
  bool hover = false;
  bool pressed = false;
  bool focused = false;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final enabled = widget.onTap != null;
    final active = widget.on;
    final fill = active
        ? Color.alphaBlend(c.accentContainer, c.surface)
        : hover && enabled
        ? c.surfaceRaised
        : c.surface;
    final ink = active || hover && enabled ? c.accentInk : c.textSecondary;
    return Semantics(
      button: true,
      selected: active,
      enabled: enabled,
      label: widget.label,
      excludeSemantics: true,
      onTap: widget.onTap,
      child: MouseRegion(
        onEnter: (_) => setState(() => hover = true),
        onExit: (_) => setState(() => hover = false),
        child: TweenAnimationBuilder<double>(
          tween: Tween(
            end:
                hover &&
                    enabled &&
                    PlatformUI.isDesktop &&
                    !AppMotion.reduce(context)
                ? -1.0
                : 0.0,
          ),
          duration: AppMotion.accessible(context, AppMotion.med),
          builder: (context, lift, child) =>
              Transform.translate(offset: Offset(0, lift), child: child),
          child: AnimatedScale(
            scale: pressed ? AppPressScale.pill : 1,
            duration: AppMotion.accessible(context, AppMotion.med),
            curve: AppMotion.easeOut,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: widget.onTap,
                onTapDown: enabled
                    ? (_) => setState(() => pressed = true)
                    : null,
                onTapUp: enabled
                    ? (_) => setState(() => pressed = false)
                    : null,
                onTapCancel: enabled
                    ? () => setState(() => pressed = false)
                    : null,
                onFocusChange: (value) => setState(() => focused = value),
                borderRadius: AppRadius.rPill,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: AnimatedContainer(
                    duration: AppMotion.accessible(context, AppMotion.fast),
                    constraints: const BoxConstraints(minHeight: 34),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: fill,
                      borderRadius: AppRadius.rPill,
                      border: Border.all(
                        color: active || hover
                            ? c.accentBorder
                            : c.borderSubtle,
                      ),
                      boxShadow: active ? AppElevation.pillOnGlow(c) : null,
                    ),
                    foregroundDecoration: focused
                        ? BoxDecoration(
                            borderRadius: AppRadius.rPill,
                            border: Border.all(color: c.accentBorder, width: 2),
                          )
                        : null,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (widget.icon case final icon?) ...[
                          Icon(icon, size: 14, color: ink),
                          const SizedBox(width: 6),
                        ],
                        Flexible(
                          child: Text(
                            widget.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.pillLabel.copyWith(color: ink),
                          ),
                        ),
                        if (widget.badge case final badge?) ...[
                          const SizedBox(width: 6),
                          badge,
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
