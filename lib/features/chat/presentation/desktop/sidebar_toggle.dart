// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/widgets/interactive.dart';

/// The workspace sidebar control shared by the full header and collapsed views.
class SidebarToggle extends StatelessWidget {
  const SidebarToggle({
    super.key,
    required this.expanded,
    required this.onTap,
    this.focusNode,
    this.compactFace = false,
  });

  final bool expanded;
  final VoidCallback onTap;
  final FocusNode? focusNode;
  final bool compactFace;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final label = expanded ? l10n.collapseSidebar : l10n.expandSidebar;
    final face = compactFace ? AppLayout.iconButton : AppLayout.hitTarget;
    final control = Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: Shortcuts(
        shortcuts: {
          const SingleActivator(LogicalKeyboardKey.enter):
              SidebarKeyboardActivateIntent(expanded),
          const SingleActivator(LogicalKeyboardKey.numpadEnter):
              SidebarKeyboardActivateIntent(expanded),
          const SingleActivator(LogicalKeyboardKey.space):
              SidebarKeyboardActivateIntent(expanded),
        },
        child: Interactive(
          style: InteractiveStyle.iconGhost,
          size: Size.square(face),
          onTap: onTap,
          semanticLabel: label,
          semanticExpanded: expanded,
          focusNode: focusNode,
          child: SizedBox.square(
            dimension: face,
            child: Center(
              child: Transform.flip(
                flipX: Directionality.of(context) == TextDirection.rtl,
                child: Icon(
                  expanded ? AppIcons.panelLeftClose : AppIcons.panelLeftOpen,
                  size: expanded ? 18 : 20,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    return TextFieldTapRegion(child: control);
  }
}

/// Asks the workspace to toggle the sidebar and move focus to its new control.
class SidebarKeyboardActivateIntent extends Intent {
  const SidebarKeyboardActivateIntent(this.collapse);

  final bool collapse;
}

/// Supplies the tablet's Expand control to the active chat's top row.
class SidebarExpandScope extends InheritedWidget {
  const SidebarExpandScope({
    super.key,
    required this.expand,
    required super.child,
  });

  final SidebarToggle? expand;

  /// Only the foreground route can attach the shell's Expand focus node.
  static SidebarToggle? of(BuildContext context) {
    final expand = context
        .dependOnInheritedWidgetOfExactType<SidebarExpandScope>()
        ?.expand;
    if (expand == null || ModalRoute.isCurrentOf(context) == false) return null;
    return expand;
  }

  @override
  bool updateShouldNotify(SidebarExpandScope oldWidget) =>
      expand != oldWidget.expand;
}
