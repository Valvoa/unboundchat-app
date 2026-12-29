// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/platform_ui.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import 'open_rail/open_corner.dart';
import 'workbench_surface.dart';

/// Shared neutral action geometry used by permission and message actions.
ButtonStyle neutralMessageActionStyle() => OutlinedButton.styleFrom(
  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
  minimumSize: const Size(0, 44),
  visualDensity: VisualDensity.standard,
);

/// Visual emphasis of an action; callers own all answer logic.
enum PermissionRequestActionStyle { primary, danger, neutral }

/// The visible result of a permission request after the user answers it.
enum PermissionRequestDecision { approved, denied }

@immutable
class PermissionRequestAction {
  const PermissionRequestAction({
    required this.label,
    required this.onPressed,
    this.key,
    this.anchorKey,
    this.busy = false,
    this.icon,
    this.style = PermissionRequestActionStyle.neutral,
  });

  final String label;
  final VoidCallback? onPressed;
  final Key? key;

  /// Optional anchor for an effect that starts at this action.
  final Key? anchorKey;

  final bool busy;
  final IconData? icon;
  final PermissionRequestActionStyle style;

  Widget build(BuildContext context) {
    final hasEmphasis = onPressed != null || busy;
    final primary =
        hasEmphasis && style == PermissionRequestActionStyle.primary;
    final danger = hasEmphasis && style == PermissionRequestActionStyle.danger;
    final buttonStyle = primary
        ? FilledButton.styleFrom(
            backgroundColor: context.chroma.accent,
            foregroundColor: context.chroma.onAccent,
            shape: RoundedRectangleBorder(
              borderRadius: PlatformUI.buttonBorderRadius,
            ),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            minimumSize: const Size(0, 44),
            visualDensity: VisualDensity.standard,
          )
        : neutralMessageActionStyle().merge(
            OutlinedButton.styleFrom(
              foregroundColor: danger ? context.chroma.danger : null,
              side: danger
                  ? BorderSide(
                      color: context.chroma.danger.withValues(alpha: 0.45),
                    )
                  : null,
            ),
          );
    final text = Text(label);
    final glyph = busy
        ? const SizedBox.square(
            dimension: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : icon == null
        ? null
        : Icon(icon, size: 16);
    return Semantics(
      key: anchorKey,
      button: true,
      label: label,
      child: primary
          ? FilledButton.icon(
              key: key,
              onPressed: onPressed,
              icon: glyph,
              label: text,
              style: buttonStyle,
            )
          : OutlinedButton.icon(
              key: key,
              onPressed: onPressed,
              icon: glyph,
              label: text,
              style: buttonStyle,
            ),
    );
  }
}

/// Shared permission shell. Domain state and callbacks stay with the caller.
class PermissionRequestCard extends StatelessWidget {
  const PermissionRequestCard({
    super.key,
    required this.icon,
    this.tone = AgentWorkbenchTone.attention,
    this.badge,
    this.title,
    this.description,
    this.detail,
    this.actions = const [],
    this.content,
    this.footer,
    this.margin,
    this.padding = const EdgeInsets.all(AppSpacing.m),
    this.openRail = false,
    this.pending = true,
    this.decision,
  });

  final IconData icon;
  final AgentWorkbenchTone tone;
  final String? badge;
  final String? title;
  final Widget? description;
  final Widget? detail;
  final List<PermissionRequestAction> actions;
  final Widget? content;
  final Widget? footer;
  final EdgeInsetsGeometry? margin;
  final EdgeInsetsGeometry padding;

  /// Opt-in to the Open Rail approval shell. Legacy shared callers keep their
  /// current appearance until they explicitly choose the new presentation.
  final bool openRail;

  /// Whether the request is still waiting. A decided card closes its corner.
  final bool pending;

  /// A local visual result; the caller still owns the permission decision.
  final PermissionRequestDecision? decision;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final attention = tone == AgentWorkbenchTone.attention;
    final foreground = decision == PermissionRequestDecision.approved
        ? chroma.success
        : attention
        ? chroma.warning
        : chroma.textTertiary;
    final hasHeading = badge != null || title != null;
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (openRail)
              Padding(
                padding: const EdgeInsetsDirectional.only(end: AppSpacing.s),
                child: Icon(
                  decision == PermissionRequestDecision.approved
                      ? AppIcons.checkCircleOutline
                      : decision == PermissionRequestDecision.denied
                      ? AppIcons.cancelOutlined
                      : AppIcons.shieldAlert,
                  size: 20,
                  color: decision == PermissionRequestDecision.approved
                      ? chroma.success
                      : foreground,
                ),
              )
            else
              Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: attention ? chroma.warningContainer : chroma.surface,
                  borderRadius: AppRadius.rS,
                  border: Border.all(
                    color: attention
                        ? chroma.warning.withValues(alpha: 0.32)
                        : chroma.borderSubtle,
                  ),
                ),
                child: Icon(icon, size: 18, color: foreground),
              ),
            if (!openRail) const SizedBox(width: AppSpacing.m),
            Expanded(
              child: hasHeading
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (badge != null)
                          Text(
                            badge!,
                            style:
                                (openRail
                                        ? AppTypography.tagMono
                                        : AppTypography.badge)
                                    .copyWith(color: foreground),
                          ),
                        if (badge != null && title != null)
                          const SizedBox(height: 3),
                        if (title != null)
                          Text(
                            title!,
                            style: openRail
                                ? AppTypography.controlLabel.copyWith(
                                    color: chroma.textPrimary,
                                  )
                                : TextStyle(
                                    fontFamily: AppTypography.fontFamily,
                                    fontSize: 14,
                                    height: 1.3,
                                    fontWeight: FontWeight.w700,
                                    color: chroma.textPrimary,
                                  ),
                          ),
                      ],
                    )
                  : _description(context),
            ),
          ],
        ),
        if (hasHeading && description != null) ...[
          const SizedBox(height: AppSpacing.m),
          _description(context),
        ],
        if (detail != null) ...[
          SizedBox(height: description != null ? AppSpacing.xs : AppSpacing.m),
          detail!,
        ],
        if (actions.isNotEmpty) ...[
          const SizedBox(height: AppSpacing.m),
          LayoutBuilder(
            builder: (context, constraints) {
              final buttons = actions
                  .map((action) => action.build(context))
                  .toList();
              final stack =
                  constraints.maxWidth < 480 ||
                  MediaQuery.textScalerOf(context).scale(1) >= 1.3;
              if (stack) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < buttons.length; i++) ...[
                      if (i > 0) const SizedBox(height: AppSpacing.s),
                      buttons[i],
                    ],
                  ],
                );
              }
              return SizedBox(
                width: double.infinity,
                child: Wrap(
                  alignment: WrapAlignment.end,
                  spacing: AppSpacing.s,
                  runSpacing: AppSpacing.s,
                  children: buttons,
                ),
              );
            },
          ),
        ],
        if (content != null) ...[
          const SizedBox(height: AppSpacing.m),
          content!,
        ],
        if (footer != null) ...[const SizedBox(height: AppSpacing.s), footer!],
      ],
    );
    if (openRail) {
      final decided = decision != null;
      final corner = OpenCornerBox(
        hot: pending && !decided,
        pixelColor: decided ? chroma.surface : chroma.warning,
        borderColor: decided
            ? chroma.borderSubtle.withValues(alpha: 0)
            : chroma.borderSubtle,
        hotBorderColor: Color.lerp(chroma.borderStrong, chroma.warning, 0.5),
        background: chroma.surface,
        radius: AppRadius.m,
        padding: const EdgeInsets.all(14),
        child: body,
      );
      return Padding(
        padding: margin ?? EdgeInsets.zero,
        child: decided
            ? DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  borderRadius: AppRadius.rM,
                  border: Border.all(color: chroma.borderSubtle),
                ),
                child: corner,
              )
            : corner,
      );
    }
    return AgentWorkbenchSurface(
      tone: tone,
      margin: margin,
      padding: padding,
      borderRadius: AppRadius.rM,
      child: body,
    );
  }

  Widget _description(BuildContext context) => DefaultTextStyle.merge(
    style: TextStyle(
      fontFamily: AppTypography.fontFamily,
      fontSize: badge == null && title == null ? 14 : 13,
      color: badge == null && title == null
          ? context.chroma.textPrimary
          : context.chroma.textSecondary,
      height: 1.5,
    ),
    child: description ?? const SizedBox.shrink(),
  );
}
