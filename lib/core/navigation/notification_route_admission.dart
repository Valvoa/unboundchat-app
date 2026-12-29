// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../errors/exceptions.dart';
import 'notification_open_timing.dart';

final notificationRouteAdmissionProvider = Provider<NotificationRouteAdmission>(
  (ref) {
    final admission = NotificationRouteAdmission();
    ref.onDispose(admission.dispose);
    return admission;
  },
);

/// Explicit notification intent outranks a background route snapshot. A route
/// request stays pending until GoRouter commits it, rather than just until go().
class NotificationRouteAdmission extends ChangeNotifier {
  int revision = 0;
  int _operations = 0;
  bool _probing = false;
  GoRouter? _router;
  String? _destination;
  NotificationOpenTiming? _routeTiming;
  bool _disposed = false;
  bool _scheduled = false;
  Completer<void>? _settled;

  bool get pending => _probing || _operations > 0 || _destination != null;

  Future<void> get settled =>
      pending ? (_settled ??= Completer<void>()).future : Future<void>.value();

  void beginStartup() => _probing = true;

  void completeStartup() {
    _probing = false;
    _changed();
  }

  /// Claim at native receipt, even when catch-up is already processing a wake.
  VoidCallback accept() {
    NotificationOpenTiming.current?.stage('admission');
    revision++;
    _operations++;
    _changed();
    var released = false;
    return () {
      if (released) return;
      released = true;
      _operations--;
      _changed();
    };
  }

  Future<void> run(Future<void> Function() action) async {
    final release = accept();
    final timing = NotificationOpenTiming.current ?? NotificationOpenTiming();
    final operationId = timing.operationId;
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiNotificationOpenStarted,
      fields: {'operationId': LogValue.count(operationId)},
    );
    _changed();
    try {
      await timing.run(action);
      AppLogger.instance.event(
        LogEvents.uiNotificationOpenOk,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.performanceBoundedOperationTimedOut
            : LogEvents.uiNotificationOpenDegraded,
        fields: {
          'operationId': LogValue.count(operationId),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.agentNotificationTimeout
                : AppErrorCode.agentNotificationTargetUnavailable,
          ),
        },
      );
    } finally {
      release();
    }
  }

  /// Expose a desktop window only after its tap's route has committed.
  Future<void> runAndRestore(
    Future<void> Function() action,
    Future<void> Function() restoreWindow,
  ) async {
    await run(action);
    await settled;
    if (!_disposed) await restoreWindow();
  }

  void go(GoRouter router, String location, {Object? extra}) {
    _router?.routerDelegate.removeListener(_committed);
    _router = router;
    _destination = location;
    _routeTiming = NotificationOpenTiming.current;
    router.routerDelegate.addListener(_committed);
    router.go(location, extra: extra);
    if (router.state.uri.toString() == location) _committed();
  }

  void _committed() {
    if (_destination == null) return;
    if (_router?.state.uri.toString() != _destination) {
      AppLogger.instance.event(
        LogEvents.uiNotificationOpenDegraded,
        fields: {
          'reason': LogValue.token('route_redirected'),
          'errorRuntimeType': LogValue.errorType(
            StateError('route_redirected'),
          ),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentNotificationTargetUnavailable,
          ),
        },
      );
    }
    if (_router?.state.uri.toString() == _destination) {
      AppLogger.instance.event(
        LogEvents.uiNotificationOpenOk,
        fields: {
          'decision': LogValue.token('route_committed'),
          if (_routeTiming case final timing?) ...{
            'operationId': LogValue.count(timing.operationId),
            'elapsedMs': LogValue.elapsed(timing.elapsed),
          },
        },
      );
    }
    _destination = null;
    _routeTiming = null;
    _router?.routerDelegate.removeListener(_committed);
    _changed();
  }

  void _changed() {
    if (!pending) {
      _settled?.complete();
      _settled = null;
    }
    // Tap replay can run while the startup shell is building. The decision is
    // synchronous; notifying ancestors waits until that build has unwound.
    if (_disposed || _scheduled) return;
    _scheduled = true;
    scheduleMicrotask(() {
      _scheduled = false;
      if (!_disposed) notifyListeners();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _settled?.complete();
    _settled = null;
    _router?.routerDelegate.removeListener(_committed);
    super.dispose();
  }
}
