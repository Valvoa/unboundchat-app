// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../bubbles/code_bubble.dart';

/// Retains the unmodified source when a visual cannot be displayed.
class UiBlockUnavailable extends StatelessWidget {
  const UiBlockUnavailable({
    super.key,
    required this.source,
    this.language = 'ui',
  });
  final String source;
  final String language;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      CodeBubble(language: language, code: source),
      const SizedBox(height: AppSpacing.xs),
      Text(
        AppLocalizations.of(context)!.uiBlockUnavailable,
        style: AppTypography.supporting,
      ),
    ],
  );
}
