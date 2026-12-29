// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';

/// Quiet shared frame for visuals within the answer's reading column.
class UiBlockSurface extends StatelessWidget {
  const UiBlockSurface({super.key, this.title, required this.child});
  final String? title;
  final Widget child;

  @override
  Widget build(BuildContext context) => Material(
    color: context.chroma.surface,
    shape: RoundedRectangleBorder(
      side: BorderSide(color: context.chroma.borderSubtle),
      borderRadius: AppRadius.rM,
    ),
    child: Padding(
      padding: const EdgeInsets.all(AppSpacing.m),
      child: SizedBox(
        width: double.infinity,
        child: DefaultTextStyle(
          style: AppTypography.chatBody.copyWith(
            color: context.chroma.textPrimary,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (title != null) ...[
                Text(title!, style: AppTypography.controlLabel),
                const SizedBox(height: AppSpacing.s),
              ],
              child,
            ],
          ),
        ),
      ),
    ),
  );
}
