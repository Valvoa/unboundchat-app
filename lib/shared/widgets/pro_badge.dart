// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/app_icons.dart';
import '../../core/config/paywall_copy.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../core/config/elevation.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Unified Pro subscription badge.
///
/// `standard`: amber-soft pill with amber lock + "Pro" label.
/// `compact`: same look at a smaller size for tight spaces.
///
/// Renders nothing on builds that sell no subscription. Gated at the leaf
/// rather than at each call site so neither an `AgentTestConfig` entitlement
/// override nor a future entitlement refactor can re-expose a "Pro" pill on a
/// build with no Pro tier.
class ProBadge extends StatelessWidget {
  final bool compact;
  final Color? backgroundColor;
  final Color? foregroundColor;
  final Color? borderColor;

  const ProBadge({
    super.key,
    this.compact = false,
    this.backgroundColor,
    this.foregroundColor,
    this.borderColor,
  });

  const ProBadge.standard({super.key})
    : compact = false,
      backgroundColor = null,
      foregroundColor = null,
      borderColor = null;

  const ProBadge.compact({super.key})
    : compact = true,
      backgroundColor = null,
      foregroundColor = null,
      borderColor = null;

  @override
  Widget build(BuildContext context) {
    if (!PaywallCopy.showPaidFeatureReminders) return const SizedBox.shrink();
    final fg = foregroundColor ?? context.chroma.warning;
    return Container(
      padding: compact
          ? const EdgeInsets.symmetric(horizontal: 6, vertical: 2)
          : const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: backgroundColor ?? context.chroma.warningContainer,
        borderRadius: AppRadius.rPill,
        border: borderColor == null ? null : Border.all(color: borderColor!),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [Text('PRO', style: AppTypography.badge.copyWith(color: fg))],
      ),
    );
  }
}

/// Small lock icon overlaid on locked premium widgets.
///
/// Absent on builds that sell no subscription: nothing is locked there, so a
/// padlock would advertise a tier that cannot be bought. Leaf-gated for the
/// same reason as [ProBadge].
class ProLockIcon extends StatelessWidget {
  final double size;

  const ProLockIcon({super.key, this.size = 12});

  @override
  Widget build(BuildContext context) {
    if (!PaywallCopy.showPaidFeatureReminders) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        shape: BoxShape.circle,
        border: Border.all(color: context.chroma.borderSubtle),
        boxShadow: AppElevation.ambient(context.chroma),
      ),
      child: Icon(AppIcons.lock, size: size, color: context.chroma.warning),
    );
  }
}
