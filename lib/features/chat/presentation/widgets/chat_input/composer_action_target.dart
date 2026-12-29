// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../../core/config/app_chroma.dart';

/// Gives existing compact composer chrome a full touch and keyboard target.
class ComposerActionTarget extends StatefulWidget {
  const ComposerActionTarget({
    super.key,
    required this.child,
    required this.onActivate,
  });
  final Widget child;
  final VoidCallback? onActivate;
  @override
  State<ComposerActionTarget> createState() => _ComposerActionTargetState();
}

class _ComposerActionTargetState extends State<ComposerActionTarget> {
  bool _focused = false;
  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    enabled: widget.onActivate != null,
    onShowFocusHighlight: (value) => setState(() => _focused = value),
    actions: {
      ActivateIntent: CallbackAction<ActivateIntent>(
        onInvoke: (_) {
          widget.onActivate?.call();
          return null;
        },
      ),
    },
    child: GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: widget.onActivate,
      child: Container(
        width: 44,
        height: 44,
        decoration: _focused
            ? BoxDecoration(
                border: Border.all(color: context.chroma.accentBorder),
                borderRadius: BorderRadius.circular(12),
              )
            : null,
        child: Center(child: widget.child),
      ),
    ),
  );
}
