// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/spacing.dart';
import '../../core/widgets/interactive.dart';

/// A circular icon control with a full 48 px touch target.
///
/// Provides a consistent visual language for all AppBar and
/// toolbar actions — a visible circle that signals "tappable"
/// without the heaviness of a filled button.
///
/// - 48px touch target, 40px visible circle
/// The visible circle uses the shared [Interactive] icon treatment.
class CircularIconButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;
  final double size;
  final Color? iconColor;
  final Widget? badge;

  const CircularIconButton({
    super.key,
    required this.icon,
    this.onPressed,
    this.tooltip,
    this.size = AppLayout.iconButton,
    this.iconColor,
    this.badge,
  });

  @override
  Widget build(BuildContext context) {
    Widget button = GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onTap: onPressed,
      child: SizedBox(
        width: 48,
        height: 48,
        child: Center(
          child: Interactive(
            style: InteractiveStyle.icon,
            borderRadius: BorderRadius.circular(AppRadius.button),
            size: Size.square(size),
            onTap: onPressed,
            child: Icon(icon, size: 20, color: iconColor),
          ),
        ),
      ),
    );

    if (badge != null) {
      button = Stack(
        clipBehavior: Clip.none,
        children: [
          button,
          PositionedDirectional(top: 4, end: 4, child: badge!),
        ],
      );
    }

    button = Semantics(button: true, enabled: onPressed != null, child: button);

    if (tooltip != null) {
      button = Tooltip(message: tooltip!, child: button);
    }

    return button;
  }
}
