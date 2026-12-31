// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/elevation.dart';
import '../../../../core/config/spacing.dart';
import '../ambient_motion.dart';
import '../open_corner.dart';

/// Open-corner frame shared by ordinary chat and Hermes composers.
class ComposerCardFrame extends StatefulWidget {
  const ComposerCardFrame({
    required this.focused,
    required this.child,
    this.dropTarget = false,
    this.replyActive = false,
    super.key,
  });

  final bool focused;
  final bool dropTarget;
  final bool replyActive;
  final Widget child;

  @override
  State<ComposerCardFrame> createState() => _ComposerCardFrameState();
}

class _ComposerCardFrameState extends State<ComposerCardFrame> {
  @override
  void didUpdateWidget(ComposerCardFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.replyActive != widget.replyActive) {
      AmbientMotion.wake(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final focused = widget.focused;
    final dropTarget = widget.dropTarget;
    return OpenCornerBox(
      radius: AppRadius.l,
      hot: focused || dropTarget,
      background: dropTarget
          ? Color.alphaBlend(c.accentContainer, c.surface)
          : c.surface,
      borderColor: dropTarget ? c.accent : c.borderStrong,
      hotBorderColor: dropTarget ? c.accent : c.accentBorder,
      shadow: focused || dropTarget ? AppElevation.composerFocus(c) : null,
      child: SizedBox(width: double.infinity, child: widget.child),
    );
  }
}
