// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import 'package:unboundchat/core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// Compact mono badge using the semantic Pro colorway.
///
/// Used inline as the `trailing` of a [SettingsRow] (e.g. the PRO indicator
/// on the Subscription tile). Distinct from the rounded [StatusPill] used
/// in screens outside the Settings hub.
class SettingsTag extends StatelessWidget {
  final String label;
  const SettingsTag(this.label, {super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: context.chroma.warningContainer,
        borderRadius: AppRadius.rXS,
      ),
      child: Text(
        label,
        style: AppTypography.tagMono.copyWith(color: context.chroma.warning),
      ),
    );
  }
}
