// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/elevation.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';

/// Semantic visual states for the agent workbench.
enum AgentWorkbenchTone { neutral, live, attention, success, danger }

/// The bounded, opaque frame used by the live, attention, and terminal run UI.
class AgentWorkbenchSurface extends StatelessWidget {
  const AgentWorkbenchSurface({
    super.key,
    required this.child,
    this.tone = AgentWorkbenchTone.neutral,
    this.padding,
    this.margin,
    this.borderRadius,
    this.emphasized = false,
    this.outlineTone,
  });

  final Widget child;
  final AgentWorkbenchTone tone;

  /// Optional state outline drawn over a [tone] surface. The retained
  /// attention template keeps the run card on its neutral surface; a run
  /// waiting on the user outlines it in the attention tone instead of
  /// tinting the whole card (which would flatten the nested decision row).
  final AgentWorkbenchTone? outlineTone;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final BorderRadius? borderRadius;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final spec = AgentWorkbenchToneSpec.resolve(context, tone);
    final outline = outlineTone == null
        ? null
        : AgentWorkbenchToneSpec.resolve(context, outlineTone!);
    final radius = borderRadius ?? AppRadius.rL;
    final content = padding == null
        ? child
        : Padding(padding: padding!, child: child);
    return Container(
      margin: margin,
      decoration: BoxDecoration(
        color: spec.background,
        borderRadius: radius,
        border: outline == null
            ? Border.all(color: spec.border)
            : Border.all(color: outline.foreground, width: 1.5),
        boxShadow: emphasized
            ? tone == AgentWorkbenchTone.live
                  ? AppElevation.accentGlow(context.chroma)
                  : AppElevation.ambient(context.chroma)
            : const [],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: Material(type: MaterialType.transparency, child: content),
      ),
    );
  }
}

/// Small editorial heading shared by plan, timeline, resources, and results.
class AgentWorkbenchSectionLabel extends StatelessWidget {
  const AgentWorkbenchSectionLabel({
    super.key,
    required this.label,
    this.icon,
    this.trailing,
    this.color,
  });

  final String label;
  final IconData? icon;
  final Widget? trailing;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final foreground = color ?? context.chroma.textTertiary;
    return Row(
      children: [
        ...?icon == null
            ? null
            : [
                Icon(icon, size: 14, color: foreground),
                const SizedBox(width: AppSpacing.s),
              ],
        Expanded(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTypography.badge.copyWith(color: foreground),
          ),
        ),
        ?trailing,
      ],
    );
  }
}

@immutable
class AgentWorkbenchToneSpec {
  const AgentWorkbenchToneSpec({
    required this.foreground,
    required this.background,
    required this.border,
  });

  final Color foreground;
  final Color background;
  final Color border;

  static AgentWorkbenchToneSpec resolve(
    BuildContext context,
    AgentWorkbenchTone tone,
  ) {
    final chroma = context.chroma;
    final (foreground, container, border) = switch (tone) {
      AgentWorkbenchTone.neutral => (
        chroma.textTertiary,
        chroma.surface,
        chroma.borderSubtle,
      ),
      AgentWorkbenchTone.live => (
        chroma.accentInk,
        chroma.accentContainer,
        chroma.accentBorder,
      ),
      AgentWorkbenchTone.attention => (
        chroma.warning,
        chroma.warningContainer,
        chroma.warning.withValues(alpha: 0.42),
      ),
      AgentWorkbenchTone.success => (
        chroma.success,
        chroma.successContainer,
        chroma.success.withValues(alpha: 0.36),
      ),
      AgentWorkbenchTone.danger => (
        chroma.danger,
        chroma.dangerContainer,
        chroma.danger.withValues(alpha: 0.38),
      ),
    };
    return AgentWorkbenchToneSpec(
      foreground: foreground,
      background: tone == AgentWorkbenchTone.neutral
          ? container
          : Color.alphaBlend(container, chroma.surface),
      border: border,
    );
  }
}
