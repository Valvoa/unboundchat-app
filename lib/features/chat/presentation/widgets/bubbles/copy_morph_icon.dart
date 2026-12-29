// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/motion.dart';

/// Copy-to-check swap shared by message actions and code blocks.
class CopyMorphIcon extends StatelessWidget {
  const CopyMorphIcon({
    required this.copied,
    required this.color,
    this.size = 16,
    super.key,
  });

  final bool copied;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: AppMotion.accessible(context, AppMotion.med),
      switchInCurve: AppMotion.easeSpring,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: ScaleTransition(
          scale: Tween<double>(begin: .5, end: 1).animate(animation),
          child: RotationTransition(
            turns: Tween<double>(begin: -40 / 360, end: 0).animate(animation),
            child: child,
          ),
        ),
      ),
      child: Icon(
        copied ? AppIcons.check : AppIcons.copy,
        key: ValueKey(copied),
        size: size,
        color: color,
      ),
    );
  }
}
