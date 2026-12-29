// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/app_icons.dart';
import '../../core/config/motion.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../core/widgets/interactive.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Style variants for the Google Sign-In button.
enum GoogleSignInStyle {
  /// Row inside the auth method card; the parent draws its border.
  card,

  /// Filled accent-gradient button. Used as the primary inline action.
  elevated,

  /// Hair-bordered ghost button. Used as secondary action.
  outlined,
}

/// Unified Google Sign-In button.
class GoogleSignInButton extends StatelessWidget {
  final GoogleSignInStyle style;
  final VoidCallback? onPressed;
  final bool isLoading;
  final String? label;
  final String? subtitle;

  const GoogleSignInButton({
    super.key,
    this.style = GoogleSignInStyle.elevated,
    this.onPressed,
    this.isLoading = false,
    this.label,
    this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    switch (style) {
      case GoogleSignInStyle.card:
        return _buildCardStyle(context);
      case GoogleSignInStyle.elevated:
        return _buildElevatedStyle();
      case GoogleSignInStyle.outlined:
        return _buildOutlinedStyle();
    }
  }

  Widget _buildCardStyle(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.settingsRow,
      onTap: isLoading ? null : onPressed,
      semanticLabel: label ?? 'Continue with Google',
      child: Row(
        children: [
          _buildGoogleIcon(),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label ?? 'Continue with Google',
                  style: AppTypography.settingsTitle.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    style: AppTypography.supporting.copyWith(
                      color: context.chroma.textTertiary,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (isLoading)
            SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: context.chroma.accent,
              ),
            )
          else
            Transform.flip(
              flipX: Directionality.of(context) == TextDirection.rtl,
              child: Icon(
                AppIcons.chevronRight,
                size: 14,
                color: context.chroma.textDisabled,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildElevatedStyle() {
    return _GradientButton(
      label: label ?? 'Continue with Google',
      isLoading: isLoading,
      icon: _buildGoogleIconSmall(),
      onPressed: onPressed,
    );
  }

  Widget _buildOutlinedStyle() {
    return _OutlinedButton(
      label: label ?? 'Continue with Google',
      isLoading: isLoading,
      icon: _buildGoogleIconSmall(),
      onPressed: onPressed,
    );
  }

  Widget _buildGoogleIcon() {
    return Container(
      width: 32,
      height: 32,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(11),
      ),
      child: Center(child: _buildGoogleG(size: 18)),
    );
  }

  Widget _buildGoogleIconSmall() {
    return Container(
      width: 18,
      height: 18,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Center(child: _buildGoogleG(size: 12)),
    );
  }

  Widget _buildGoogleG({required double size}) {
    return Text(
      'G',
      style: TextStyle(
        fontSize: size,
        fontWeight: FontWeight.bold,
        color: const Color(0xFF4285F4),
      ),
    );
  }
}

class _GradientButton extends StatefulWidget {
  final String label;
  final bool isLoading;
  final Widget icon;
  final VoidCallback? onPressed;

  const _GradientButton({
    required this.label,
    required this.isLoading,
    required this.icon,
    required this.onPressed,
  });

  @override
  State<_GradientButton> createState() => _GradientButtonState();
}

class _GradientButtonState extends State<_GradientButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final disabled = widget.onPressed == null || widget.isLoading;
    return MouseRegion(
      onEnter: (_) {
        if (!disabled) setState(() => _hovered = true);
      },
      onExit: (_) => setState(() => _hovered = false),
      cursor: disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.isLoading ? null : widget.onPressed,
        behavior: HitTestBehavior.opaque,
        child: Opacity(
          opacity: disabled && !widget.isLoading ? 0.5 : 1.0,
          child: AnimatedContainer(
            duration: AppMotion.accessible(context, AppMotion.med),
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.l,
              vertical: AppSpacing.m,
            ),
            decoration: BoxDecoration(
              gradient: context.chroma.accentGradient,
              borderRadius: BorderRadius.circular(AppRadius.s),
              boxShadow: [
                BoxShadow(
                  color: context.chroma.accentGlow.withValues(
                    alpha: _hovered ? 0.55 : 0.4,
                  ),
                  blurRadius: 24,
                  offset: const Offset(0, 12),
                  spreadRadius: -10,
                ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (widget.isLoading)
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                else ...[
                  widget.icon,
                  const SizedBox(width: AppSpacing.s),
                  Flexible(
                    child: Text(
                      widget.label,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _OutlinedButton extends StatefulWidget {
  final String label;
  final bool isLoading;
  final Widget icon;
  final VoidCallback? onPressed;

  const _OutlinedButton({
    required this.label,
    required this.isLoading,
    required this.icon,
    required this.onPressed,
  });

  @override
  State<_OutlinedButton> createState() => _OutlinedButtonState();
}

class _OutlinedButtonState extends State<_OutlinedButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final disabled = widget.onPressed == null || widget.isLoading;
    return MouseRegion(
      onEnter: (_) {
        if (!disabled) setState(() => _hovered = true);
      },
      onExit: (_) => setState(() => _hovered = false),
      cursor: disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.isLoading ? null : widget.onPressed,
        behavior: HitTestBehavior.opaque,
        child: Opacity(
          opacity: disabled && !widget.isLoading ? 0.5 : 1.0,
          child: AnimatedContainer(
            duration: AppMotion.accessible(context, AppMotion.fast),
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.l,
              vertical: AppSpacing.m,
            ),
            decoration: BoxDecoration(
              color: _hovered
                  ? context.chroma.surfaceRaised
                  : context.chroma.surface,
              borderRadius: BorderRadius.circular(AppRadius.s),
              border: Border.all(
                color: _hovered
                    ? context.chroma.accentBorder
                    : context.chroma.borderSubtle,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (widget.isLoading)
                  SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: context.chroma.accent,
                    ),
                  )
                else ...[
                  widget.icon,
                  const SizedBox(width: AppSpacing.s),
                  Flexible(
                    child: Text(
                      widget.label,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: _hovered
                            ? context.chroma.accent
                            : context.chroma.textPrimary,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
