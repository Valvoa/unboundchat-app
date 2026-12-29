// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';

/// Content-free correlation carried across notification routing boundaries.
final class NotificationOpenTiming {
  NotificationOpenTiming() : operationId = ++_nextId;

  static final Object _zoneKey = Object();
  static int _nextId = 0;
  static NotificationOpenTiming? get current =>
      Zone.current[_zoneKey] as NotificationOpenTiming?;
  final int operationId;
  final Stopwatch _watch = Stopwatch()..start();
  Duration get elapsed => _watch.elapsed;

  T run<T>(T Function() action) =>
      runZoned(action, zoneValues: {_zoneKey: this});

  void stage(String stage, {Duration? duration, Duration? delay}) {
    AppLogger.instance.event(
      LogEvents.uiNotificationOpenOk,
      releaseVisible: true,
      fields: {
        'operationId': LogValue.count(operationId),
        'decision': LogValue.token(stage),
        'elapsedMs': LogValue.elapsed(_watch.elapsed),
        if (duration != null) 'durationMs': LogValue.elapsed(duration),
        if (delay != null) 'delayMs': LogValue.elapsed(delay),
      },
    );
  }

  Future<T> measure<T>(String stage, Future<T> Function() action) async {
    final watch = Stopwatch()..start();
    this.stage('${stage}_started');
    try {
      return await action();
    } finally {
      this.stage(stage, duration: watch.elapsed);
    }
  }
}
