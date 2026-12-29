// SPDX-License-Identifier: MIT
import 'dart:async';

import 'chat_transition_diagnostics.dart';
import '../performance/ui_work_context.dart';

import 'package:flutter/widgets.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_event.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';

/// Passive route/lifecycle evidence: never schedules a frame or changes routes.
class NavigationDiagnostics with WidgetsBindingObserver {
  NavigationDiagnostics() {
    WidgetsBinding.instance.addObserver(this);
  }

  /// One observer per navigator; a shell's stack is not the root stack.
  final observers = [
    DiagnosticNavigationObserver('root'),
    DiagnosticNavigationObserver('startup'),
    DiagnosticNavigationObserver('workspace'),
  ];

  static const frameWindow = Duration(seconds: 2);
  AppLifecycleState? _state;
  Timer? _timer;
  final _elapsed = Stopwatch();
  int _generation = 0;
  bool _frameObserved = false;
  bool _needsFrameProbe = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_state == state) return;
    _state = state;
    _timer?.cancel();
    final generation = ++_generation;
    _frameObserved = false;
    _report(LogEvents.uiNavigationLifecycleObserved);
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _needsFrameProbe = true;
    }
    if (state != AppLifecycleState.resumed) return;
    // Focus-only inactive/resumed changes can reuse a perfectly valid frame.
    // Only background returns need evidence of a fresh draw.
    if (!_needsFrameProbe) return;
    _needsFrameProbe = false;

    _elapsed
      ..reset()
      ..start();
    _timer = Timer(frameWindow, () {
      _report(LogEvents.uiResumeFrameTimedOut, elapsed: _elapsed.elapsed);
    });
    // Do not request a frame: that would hide a missing redraw after resume.
    // This proves framework draw completion, not native surface presentation.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (generation != _generation) return;
      _frameObserved = true;
      _timer?.cancel();
      _report(LogEvents.uiResumeFrameObserved, elapsed: _elapsed.elapsed);
    });
  }

  void _report(LogEvent event, {Duration? elapsed}) {
    AppLogger.instance.event(
      event,
      fields: {
        'state': LogValue.token(_state?.name ?? 'unknown'),
        'rootDepth': LogValue.count(observers[0].depth),
        'rootKind': LogValue.token(observers[0].topKind),
        'startupDepth': LogValue.count(observers[1].depth),
        'startupKind': LogValue.token(observers[1].topKind),
        'workspaceDepth': LogValue.count(observers[2].depth),
        'workspaceKind': LogValue.token(observers[2].topKind),
        'framesEnabled': LogValue.flag(WidgetsBinding.instance.framesEnabled),
        'frameScheduled': LogValue.flag(
          WidgetsBinding.instance.hasScheduledFrame,
        ),
        'frameworkFrame': LogValue.flag(_frameObserved),
        if (elapsed != null) 'windowMs': LogValue.elapsed(frameWindow),
        if (elapsed != null) 'elapsedMs': LogValue.elapsed(elapsed),
      },
    );
  }

  void dispose() {
    _generation++;
    _timer?.cancel();
    _elapsed.stop();
    WidgetsBinding.instance.removeObserver(this);
    for (final observer in observers) {
      observer._clearOwnership();
    }
  }
}

/// Records popup and imperative routes too, without recording their names.
class DiagnosticNavigationObserver extends NavigatorObserver {
  DiagnosticNavigationObserver(this.navigatorKind);

  final String navigatorKind;
  final _routes = <Route<dynamic>>[];
  WeakReference<NavigatorState>? _owner;
  final _retiring = <Object>{};
  int _revision = 0;
  int _needsPaintAfter = 0;

  int get revision => _revision;

  /// [paintedRevision] comes from the mounted route witness after paint.
  bool isUncovered(
    ModalRoute<dynamic> expectedRoute, {
    required int? paintedRevision,
  }) {
    final owner = navigator;
    return owner != null &&
        owner.mounted &&
        identical(owner, _owner?.target) &&
        identical(owner, expectedRoute.navigator) &&
        expectedRoute.isFirst &&
        expectedRoute.isCurrent &&
        !expectedRoute.offstage &&
        expectedRoute.animation?.isCompleted == true &&
        !owner.userGestureInProgress &&
        _retiring.isEmpty &&
        paintedRevision != null &&
        paintedRevision >= _needsPaintAfter;
  }

  bool _recordChange(Route<dynamic>? route) {
    // GoRouter forwards shell callbacks to root observers. Use the attached
    // navigator for admission while leaving the diagnostic stack as it was.
    final owner = navigator;
    if (owner == null || !identical(owner, route?.navigator)) return false;
    if (!identical(owner, _owner?.target)) {
      _clearOwnership();
      _owner = WeakReference(owner);
    }
    _revision++;
    return true;
  }

  void _clearOwnership() {
    _owner = null;
    _retiring.clear();
    _needsPaintAfter = 0;
  }

  void _recordRetirement(Route<dynamic> route) {
    if (route is TransitionRoute<dynamic>) {
      // The callback retains a marker, allowing teardown to release the record
      // without keeping a reference to the retired route.
      final marker = Object();
      _retiring.add(marker);
      unawaited(
        route.completed.then<void>((_) {
          _retiring.remove(marker);
        }),
      );
    } else {
      _needsPaintAfter = _revision;
    }
  }

  int get depth => navigator == null ? 0 : _routes.length;
  String get topKind => depth == 0 ? 'empty' : _kind(_routes.last);

  static String _kind(Route<dynamic> route) {
    if (route is PopupRoute) return 'popup';
    final name = route.settings.name;
    return switch (name) {
      '/' => 'home',
      '/search' => 'search',
      '/chat/new' => 'new_chat',
      _ when name != null && RegExp(r'^/chat/[0-9]+$').hasMatch(name) => 'chat',
      _ => route is PageRoute ? 'other_page' : 'other_route',
    };
  }

  void _report(String action) {
    UiWorkContext.route(topKind);
    AppLogger.instance.event(
      LogEvents.uiNavigationStackObserved,
      fields: {
        'navigator': LogValue.token(navigatorKind),
        'action': LogValue.token(action),
        'depth': LogValue.count(depth),
        'topKind': LogValue.token(topKind),
        'empty': LogValue.flag(depth == 0),
      },
    );
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _recordChange(route);
    // Shell navigators can be unmounted and later rebuilt with this observer.
    // Their first push starts a fresh stack; dispose emits no didRemove calls.
    if (previousRoute == null) _routes.clear();
    _routes.add(route);
    ChatTransitionDiagnostics.pushed(route);
    _report('push');
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_recordChange(route)) _recordRetirement(route);
    _routes.remove(route);
    ChatTransitionDiagnostics.popped(route, previousRoute);
    _report('pop');
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_recordChange(route)) _recordRetirement(route);
    _routes.remove(route);
    ChatTransitionDiagnostics.removed(route);
    _report('remove');
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (_recordChange(newRoute ?? oldRoute) && oldRoute != null) {
      _recordRetirement(oldRoute);
    }
    final index = oldRoute == null ? -1 : _routes.indexOf(oldRoute);
    if (index >= 0) {
      if (newRoute == null) {
        _routes.removeAt(index);
      } else {
        _routes[index] = newRoute;
      }
    }
    if (oldRoute != null) ChatTransitionDiagnostics.removed(oldRoute);
    if (newRoute != null) ChatTransitionDiagnostics.pushed(newRoute);
    _report('replace');
  }

  @override
  void didStartUserGesture(
    Route<dynamic> route,
    Route<dynamic>? previousRoute,
  ) {
    _recordChange(route);
  }

  @override
  void didStopUserGesture() {
    // A forwarded stop has no route argument. A revision invalidation is safe
    // even in that case, and admission reads the local navigator's gesture.
    _revision++;
  }
}
