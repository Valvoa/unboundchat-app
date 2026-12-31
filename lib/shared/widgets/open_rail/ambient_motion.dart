// SPDX-License-Identifier: MIT
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../../core/config/motion.dart';

/// One window clock for the field, corner pixels and floating logo.
/// Only the painters listen to its ticks. User input never rebuilds the host.
class AmbientMotion extends StatefulWidget {
  const AmbientMotion({required this.child, super.key});

  final Widget child;

  /// Resume for a reply boundary or an edit from a software keyboard.
  static void wake(BuildContext context) {
    if (TickerMode.getValuesNotifier(context).value.enabled) {
      context.findAncestorStateOfType<_AmbientMotionState>()?._wake();
    }
  }

  @override
  State<AmbientMotion> createState() => _AmbientMotionState();
}

class _AmbientMotionState extends State<AmbientMotion>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  static const _window = Duration(seconds: 6);
  static const _start = Duration(milliseconds: 400);
  static const _end = Duration(milliseconds: 900);

  final _listeners = <ValueChanged<Duration>>{};
  late final Ticker _ticker;
  Duration _last = Duration.zero;
  Duration _rest = _window;
  Duration _accelerate = Duration.zero;
  double _initialSpeed = 1;
  double _speed = 1;
  bool _hidden = false;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_tick);
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_key);
    _hidden = _isHidden(WidgetsBinding.instance.lifecycleState);
  }

  bool _key(KeyEvent event) {
    if (event is KeyDownEvent || event is KeyRepeatEvent) _wake();
    return false;
  }

  bool _isHidden(AppLifecycleState? state) =>
      state == AppLifecycleState.hidden ||
      state == AppLifecycleState.paused ||
      state == AppLifecycleState.detached;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _hidden = _isHidden(state);
    if (_hidden) _stop();
    if (state == AppLifecycleState.resumed) _wake();
  }

  void _subscribe(ValueChanged<Duration> listener) {
    _listeners.add(listener);
    _wake();
  }

  void _unsubscribe(ValueChanged<Duration> listener) {
    _listeners.remove(listener);
    if (_listeners.isEmpty) _stop();
  }

  void _stop() {
    _ticker.stop();
    _speed = 0;
  }

  void _wake() {
    if (_hidden || _listeners.isEmpty) return;
    if (!_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
      _accelerate = _last;
      _initialSpeed = _speed;
    } else if (_last > _rest - _end) {
      // An interaction during the coast picks up at the current speed.
      _accelerate = _last;
      _initialSpeed = _speed;
    }
    _rest = _last + _window;
  }

  // Ease the time coordinate itself. The full-speed tangent of Flutter's
  // easeIn/easeOut cubics is 1/.58, so scale it to meet the linear span.
  double _time(Duration elapsed) {
    const scale = .58;
    final t = elapsed - _accelerate;
    if (_initialSpeed < 1 && t < _start) {
      final progress = t.inMicroseconds / _start.inMicroseconds;
      final eased = scale * Curves.easeIn.transform(progress);
      return _start.inMicroseconds *
          (_initialSpeed * progress + (1 - _initialSpeed) * eased);
    }
    final linear =
        t.inMicroseconds -
        (1 - _initialSpeed) * (1 - scale) * _start.inMicroseconds;
    final coast = elapsed - (_rest - _end);
    if (coast.isNegative) return linear;
    final progress = coast.inMicroseconds / _end.inMicroseconds;
    return linear -
        coast.inMicroseconds +
        scale * _end.inMicroseconds * Curves.easeOut.transform(progress);
  }

  void _tick(Duration elapsed) {
    final now = elapsed < _rest ? elapsed : _rest;
    final step = (now - _last).inMicroseconds;
    if (step > 0) {
      final us = (_time(now) - _time(_last)).round().clamp(0, step);
      _speed = us / step;
      _last = now;
      if (us > 0) {
        final delta = Duration(microseconds: us);
        for (final listener in _listeners) {
          listener(delta);
        }
      }
    }
    if (now == _rest) _stop();
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_key);
    WidgetsBinding.instance.removeObserver(this);
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    opaque: false,
    onEnter: (_) => _wake(),
    child: Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _wake(),
      onPointerSignal: (event) {
        if (event is PointerScrollEvent) _wake();
      },
      onPointerPanZoomUpdate: (_) => _wake(),
      child: NotificationListener<ScrollUpdateNotification>(
        onNotification: (_) {
          _wake();
          return false;
        },
        child: widget.child,
      ),
    ),
  );
}

/// Connects a decoration to its window while the route permits motion.
mixin AmbientDecoration<T extends StatefulWidget> on State<T> {
  _AmbientMotionState? _clock;

  /// Advance the painter by the eased interval, preserving phase across rests.
  void onAmbientTick(Duration delta);

  /// Call when eligibility changes, including changes to route visibility.
  void syncAmbientMotion({bool active = true}) {
    final enabled =
        active &&
        AppMotionFx.ambientLoopsEnabled &&
        TickerMode.valuesOf(context).enabled &&
        !AppMotion.reduce(context);
    final next = enabled
        ? context.findAncestorStateOfType<_AmbientMotionState>()
        : null;
    if (_clock == next) return;
    _clock?._unsubscribe(onAmbientTick);
    _clock = next;
    _clock?._subscribe(onAmbientTick);
  }

  @override
  void dispose() {
    _clock?._unsubscribe(onAmbientTick);
    super.dispose();
  }
}
