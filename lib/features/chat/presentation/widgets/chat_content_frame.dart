// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';

/// The readable-width frame retained for agent workbench messages.
///
/// Agent workbench rows keep this wider measure for their execution flow.
class ChatContentFrame extends StatelessWidget {
  const ChatContentFrame({
    super.key,
    required this.child,
    this.alignment = Alignment.topCenter,
    this.padding,
    this.frameKey,
  });

  /// Total frame width, including its responsive horizontal gutters.
  static const double maxWidth = 920;

  final Widget child;
  final AlignmentGeometry alignment;
  final EdgeInsetsGeometry? padding;
  final Key? frameKey;

  @override
  Widget build(BuildContext context) {
    final horizontal = PlatformUI.isDesktop ? AppSpacing.xl : AppSpacing.l;
    return Align(
      alignment: alignment,
      child: ConstrainedBox(
        key: frameKey,
        constraints: const BoxConstraints(maxWidth: maxWidth),
        child: Padding(
          padding: padding ?? EdgeInsets.symmetric(horizontal: horizontal),
          child: SizedBox(width: double.infinity, child: child),
        ),
      ),
    );
  }
}
