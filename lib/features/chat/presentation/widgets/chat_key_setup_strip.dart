// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';

/// Strip above the chat that points to API key setup: the free message count,
/// or the "subscription still needs a key" reminder.
///
/// The message never truncates. When the message and [actionLabel] do not fit
/// on one line, the action moves under the message instead of squeezing it.
/// The whole strip is the tap target, so a narrow phone keeps a target of at
/// least 44 logical pixels without a taller button.
class ChatKeySetupStrip extends StatelessWidget {
  const ChatKeySetupStrip({
    super.key,
    required this.icon,
    required this.message,
    required this.actionLabel,
    required this.onAction,
    this.warning = false,
  });

  final IconData icon;
  final String message;
  final String actionLabel;
  final VoidCallback onAction;

  /// Low quota: the strip switches to the error container colours.
  final bool warning;

  static const double minTapHeight = AppLayout.hitTarget;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final background = warning
        ? colorScheme.errorContainer
        : colorScheme.tertiaryContainer;
    final foreground = warning
        ? colorScheme.onErrorContainer
        : colorScheme.onTertiaryContainer;
    final messageStyle = textTheme.bodySmall?.copyWith(color: foreground);
    final actionStyle = textTheme.labelMedium?.copyWith(
      color: foreground,
      fontWeight: FontWeight.w600,
    );

    return Semantics(
      button: true,
      label: '$message. $actionLabel',
      onTap: onAction,
      excludeSemantics: true,
      child: Material(
        color: background,
        child: InkWell(
          onTap: onAction,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: double.infinity,
              minHeight: minTapHeight,
            ),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.l,
                  vertical: AppSpacing.s,
                ),
                child: Row(
                  children: [
                    Icon(icon, size: AppSpacing.l, color: foreground),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: AppSpacing.m,
                        runSpacing: AppSpacing.xs / 2,
                        children: [
                          Text(message, style: messageStyle),
                          Text(actionLabel, style: actionStyle),
                        ],
                      ),
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    Icon(
                      AppIcons.chevronRight,
                      size: AppSpacing.l,
                      color: foreground,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
