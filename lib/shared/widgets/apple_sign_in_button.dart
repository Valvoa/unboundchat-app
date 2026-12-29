// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/app_icons.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../core/widgets/interactive.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Sign in with Apple row inside the auth method card.
///
/// Mirrors [GoogleSignInButton.card] visually so the auth method screen
/// has consistent row heights and tap targets across providers.
///
/// Per Apple HIG (Sign in with Apple guidelines), uses the Apple logo
/// glyph and the "Continue with Apple" copy. Black icon-tile background
/// matches the reference button style on iOS / macOS.
class AppleSignInButton extends StatelessWidget {
  final VoidCallback? onPressed;
  final bool isLoading;
  final String? label;
  final String? subtitle;

  const AppleSignInButton({
    super.key,
    this.onPressed,
    this.isLoading = false,
    this.label,
    this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.settingsRow,
      onTap: isLoading ? null : onPressed,
      semanticLabel: label ?? 'Continue with Apple',
      child: Row(
        children: [
          _buildAppleIcon(),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label ?? 'Continue with Apple',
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

  Widget _buildAppleIcon() {
    return Container(
      width: 32,
      height: 32,
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(11),
      ),
      child: const Center(
        child: Icon(Icons.apple, color: Colors.white, size: 20),
      ),
    );
  }
}
