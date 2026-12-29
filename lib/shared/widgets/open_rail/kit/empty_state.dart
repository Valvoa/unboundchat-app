// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../animated_ub_logo.dart';

/// Shared empty-state block for screens without content yet.
class OpenRailEmptyState extends StatelessWidget {
  const OpenRailEmptyState({
    required this.title,
    this.message,
    this.action,
    this.logo = 64,
    super.key,
  });

  final String title;
  final String? message;
  final Widget? action;
  final double logo;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: AppLayout.emptyChatMax),
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedUbLogo(dimension: logo, alive: true),
              const SizedBox(height: 14),
              Text(
                title,
                textAlign: TextAlign.center,
                style: AppTypography.stubTitleSerif.copyWith(
                  color: c.textPrimary,
                ),
              ),
              if (message case final text?) ...[
                const SizedBox(height: 14),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 340),
                  child: Text(
                    text,
                    textAlign: TextAlign.center,
                    style: AppTypography.stubBody.copyWith(
                      color: c.textTertiary,
                    ),
                  ),
                ),
              ],
              if (action case final child?) ...[
                const SizedBox(height: 14),
                child,
              ],
            ],
          ),
        ),
      ),
    );
  }
}
