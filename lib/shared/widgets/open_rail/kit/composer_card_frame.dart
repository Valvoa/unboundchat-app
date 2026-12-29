// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/elevation.dart';
import '../../../../core/config/spacing.dart';
import '../open_corner.dart';

/// Open-corner frame shared by ordinary chat and Hermes composers.
class ComposerCardFrame extends StatelessWidget {
  const ComposerCardFrame({
    required this.focused,
    required this.child,
    this.dropTarget = false,
    super.key,
  });

  final bool focused;
  final bool dropTarget;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return OpenCornerBox(
      radius: AppRadius.l,
      hot: focused || dropTarget,
      background: dropTarget
          ? Color.alphaBlend(c.accentContainer, c.surface)
          : c.surface,
      borderColor: dropTarget ? c.accent : c.borderStrong,
      hotBorderColor: dropTarget ? c.accent : c.accentBorder,
      shadow: focused || dropTarget ? AppElevation.composerFocus(c) : null,
      child: SizedBox(width: double.infinity, child: child),
    );
  }
}
