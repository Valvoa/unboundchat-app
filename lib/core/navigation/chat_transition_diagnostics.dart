// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_event.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';

/// Route-owned clocks. Never holds a provider, transcript, socket or route name.
/// A frame receipt means framework paint, not native display presentation.
abstract final class ChatTransitionDiagnostics {
  static final _visits = Expando<_ChatVisit>();
  static int _nextTransition = 0;

  static void pushed(Route<dynamic> route) {
    // GoRouter forwards shell events to root observers with the SAME route.
    // Keep the original clock instead of replacing it with an orphan visit.
    if (_visits[route] != null) return;
    if (!RegExp(r'^/chat/[0-9]+$').hasMatch(route.settings.name ?? '')) {
      return;
    }
    final visit = _ChatVisit(++_nextTransition);
    _visits[route] = visit;
    visit.report(LogEvents.chatOpenFrameStarted, phase: 'push');
  }

  static void identify(BuildContext context, {required String engine}) {
    final route = ModalRoute.of(context);
    if (route != null) _visits[route]?.engine = engine;
  }

  /// Called only once the transcript's first page (including empty) is ready.
  static void messagesReady(
    BuildContext context, {
    required String engine,
    required int messageCount,
  }) {
    final route = ModalRoute.of(context);
    if (route == null) return;
    final visit = _visits[route];
    if (visit == null || visit.popped || visit.frameQueued) return;
    visit.engine = engine;
    visit.firstMessageCount = messageCount;
    visit.frameQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (visit.popped || !route.isCurrent) {
        visit.frameQueued = false;
        return;
      }
      visit.opened = true;
      visit.report(LogEvents.chatOpenFrameOk, phase: 'messages');
    });
  }

  static void popped(Route<dynamic> route, Route<dynamic>? previous) {
    final visit = _visits[route];
    if (visit == null || visit.popped) return;
    visit.popped = true;
    if (!visit.opened) {
      visit.report(
        LogEvents.chatOpenFrameCancelled,
        phase: 'pop_before_messages',
      );
    }
    visit.clock
      ..reset()
      ..start();
    visit.destination = previous?.settings.name == '/' ? 'list' : 'other';
    visit.report(LogEvents.chatExitFrameStarted, phase: 'pop');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      visit.report(LogEvents.chatExitFrameOk, phase: 'first_frame');
    });
    // The first frame can still be covered by the reverse animation. Record
    // its end too, so the configured animation is not mistaken for DB work.
    if (route is TransitionRoute && route.animation != null) {
      final animation = route.animation!;
      void finished(AnimationStatus status) {
        if (status != AnimationStatus.dismissed) return;
        animation.removeStatusListener(finished);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          visit.report(LogEvents.chatExitFrameOk, phase: 'revealed');
        });
      }

      if (animation.status == AnimationStatus.dismissed) {
        finished(AnimationStatus.dismissed);
      } else {
        animation.addStatusListener(finished);
      }
    }
  }

  static void removed(Route<dynamic> route) {
    final visit = _visits[route];
    if (visit == null || visit.popped || visit.opened) return;
    visit.popped = true;
    visit.report(LogEvents.chatOpenFrameCancelled, phase: 'removed');
  }
}

final class _ChatVisit {
  _ChatVisit(this.transitionId);
  final int transitionId;
  int firstMessageCount = 0;
  final clock = Stopwatch()..start();
  String engine = 'unknown';
  String destination = 'chat';
  bool frameQueued = false;
  bool opened = false;
  bool popped = false;

  void report(LogEvent event, {required String phase}) {
    AppLogger.instance.event(
      event,
      fields: {
        'engine': LogValue.token(engine),
        'destination': LogValue.token(destination),
        'transitionId': LogValue.count(transitionId),
        'firstMessageCount': LogValue.count(firstMessageCount),
        'phase': LogValue.token(phase),
        'elapsedMs': LogValue.elapsed(clock.elapsed),
      },
    );
  }
}
