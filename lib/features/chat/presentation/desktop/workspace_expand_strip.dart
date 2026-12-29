// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import 'sidebar_toggle.dart';

/// Tablet-only chrome column that keeps Expand reachable on full pages pushed
/// over the workspace's routed pages while the sidebar is hidden.
class WorkspaceExpandStrip extends StatelessWidget {
  const WorkspaceExpandStrip({
    super.key,
    required this.visible,
    required this.toggle,
  });

  /// Route name for pushed pages that must not offer Expand, such as pickers
  /// that would strand a pending choice behind the sidebar.
  static const optOutName = 'workspace-expand-strip-opt-out';

  /// Matches an app bar's default leading slot.
  static const double width = 56;

  final bool visible;
  final SidebarToggle toggle;

  /// Whether the workspace navigator's top page is one the strip serves.
  static bool pushedPageOnTop(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<WorkspaceExpandStripRoutes>()
          ?.notifier
          ?.value ??
      false;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return TweenAnimationBuilder<double>(
      tween: Tween(end: visible ? width : 0),
      duration: AppMotion.accessible(context, AppMotion.fast),
      curve: AppMotion.easeOut,
      builder: (context, shown, child) => shown == 0
          ? const SizedBox.shrink()
          : ClipRect(
              child: SizedBox(
                width: shown,
                child: OverflowBox(
                  alignment: AlignmentDirectional.centerStart,
                  minWidth: width,
                  maxWidth: width,
                  child: child,
                ),
              ),
            ),
      child: Semantics(
        container: true,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: chroma.chrome,
            border: BorderDirectional(
              end: BorderSide(color: chroma.borderSubtle),
            ),
          ),
          child: Column(
            children: [
              SizedBox(
                height: width,
                // The header's Expand takes the shared focus node back while
                // the strip is closing.
                child: visible ? Center(child: toggle) : null,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Hands the workspace navigator's route state to the shell around it.
class WorkspaceExpandStripRoutes
    extends InheritedNotifier<ValueListenable<bool>> {
  const WorkspaceExpandStripRoutes({
    super.key,
    required WorkspaceExpandStripObserver observer,
    required super.child,
  }) : super(notifier: observer);
}

/// Reports whether the workspace navigator's topmost opaque route is a page
/// pushed imperatively over the routed pages and not opted out.
class WorkspaceExpandStripObserver extends NavigatorObserver
    with ChangeNotifier
    implements ValueListenable<bool> {
  final _routes = <Route<dynamic>>[];
  bool _value = false;
  bool _scheduled = false;

  @override
  bool get value => _value;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.add(route);
    _changed();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    _changed();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    _changed();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final index = oldRoute == null ? -1 : _routes.indexOf(oldRoute);
    if (index >= 0) _routes.removeAt(index);
    if (newRoute != null) {
      _routes.insert(index >= 0 ? index : _routes.length, newRoute);
    }
    _changed();
  }

  // The navigator reports router page changes while it builds, when the shell
  // above it cannot be marked dirty.
  void _changed() {
    if (_scheduled) return;
    _scheduled = true;
    scheduleMicrotask(() {
      _scheduled = false;
      final next = _pushedPageOnTop();
      if (next == _value) return;
      _value = next;
      notifyListeners();
    });
  }

  bool _pushedPageOnTop() {
    for (final route in _routes.reversed) {
      if (route is! ModalRoute || !route.opaque) continue;
      return route is PageRoute &&
          route.settings is! Page &&
          route.settings.name != WorkspaceExpandStrip.optOutName;
    }
    return false;
  }
}
