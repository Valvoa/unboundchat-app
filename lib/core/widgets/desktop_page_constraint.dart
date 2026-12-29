// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../config/layout_class.dart';

/// Centers and constrains content max-width on desktop, no-op on mobile.
class DesktopPageConstraint extends StatelessWidget {
  const DesktopPageConstraint({
    super.key,
    required this.child,
    this.maxWidth = 760,
  });

  final Widget child;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    if (!AppLayoutClass.of(context).isSplit) return child;
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: child,
      ),
    );
  }
}
