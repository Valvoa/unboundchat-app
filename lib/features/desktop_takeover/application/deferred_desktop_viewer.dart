// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../domain/desktop_viewer.dart';

/// Joins asynchronous key/connection admission before exposing any surface.
final class DeferredDesktopViewer extends DesktopViewer {
  DeferredDesktopViewer(this.create);
  final Future<DesktopViewer> Function() create;
  DesktopViewer? _viewer;
  Future<void>? _opening;
  Completer<DesktopViewer>? _creationCancellation;
  bool _disposed = false;
  int _fence = 0;
  DesktopViewerState _state = DesktopViewerState.disconnected;
  Object _surface = Object();
  @override
  DesktopViewerState get state => _viewer?.state ?? _state;
  @override
  bool get biometricPromptActive => _viewer?.biometricPromptActive ?? false;
  @override
  bool get canHandBack => _viewer?.canHandBack ?? false;
  @override
  Object get surfaceGeneration => _viewer?.surfaceGeneration ?? _surface;
  void _changed() {
    AppLogger.instance.event(
      LogEvents.agentDesktopStateObserved,
      releaseVisible: true,
      fields: {'state': LogValue.token(state.name)},
    );
    if (!_disposed) notifyListeners();
  }

  @override
  Future<void> open() {
    if (_disposed) return Future.value();
    final pending = _opening;
    if (pending != null) return pending;
    final completion = Completer<void>();
    _opening = completion.future;
    completion.complete(
      _open().whenComplete(() {
        if (identical(_opening, completion.future)) _opening = null;
      }),
    );
    return completion.future;
  }

  void _failure(Object error, Duration elapsed) {
    final cancelled = error is AsyncOperationCancelledException;
    final timedOut = error is TimeoutException;
    AppLogger.instance.event(
      cancelled
          ? LogEvents.performanceBoundedOperationCancelled
          : timedOut
          ? LogEvents.agentDesktopOperationTimedOut
          : LogEvents.agentDesktopOperationFailed,
      error: error,
      releaseVisible: true,
      fields: {
        'operation': LogValue.token('viewer_create'),
        'elapsedMs': LogValue.elapsed(elapsed),
        'errorCode': LogValue.errorCode(
          cancelled
              ? AppErrorCode.asyncOperationCancelled
              : timedOut
              ? AppErrorCode.desktopOperationTimedOut
              : AppErrorCode.desktopOperationFailed,
        ),
      },
    );
  }

  Future<DesktopViewer> _create(int fence) async {
    final watch = Stopwatch()..start();
    try {
      final viewer = await create();
      // Creation cannot be aborted at its dependencies. Never install or open
      // a result whose deadline or owner has already retired it.
      if (_disposed || fence != _fence) {
        viewer.dispose();
        throw const AsyncOperationCancelledException('desktop_retired');
      }
      return viewer;
    } catch (error) {
      if (_disposed || fence != _fence) _failure(error, watch.elapsed);
      rethrow;
    }
  }

  Future<void> _open() async {
    if (_disposed) return;
    if (_viewer != null) return _viewer!.open();
    AppLogger.instance.event(
      LogEvents.agentDesktopOperationStarted,
      releaseVisible: true,
      fields: {'operation': LogValue.token('viewer_create')},
    );
    final fence = ++_fence;
    final cancellation = Completer<DesktopViewer>();
    _creationCancellation = cancellation;
    final watch = Stopwatch()..start();
    _state = DesktopViewerState.connecting;
    _changed();
    try {
      final viewer = await bounded(
        Future.any([_create(fence), cancellation.future]),
        within: InteractionBudgets.network,
        onTimeout: LogEvents.agentDesktopOperationTimedOut,
        reportError: _failure,
      );
      if (_disposed || fence != _fence) {
        viewer.dispose();
        return;
      }
      _creationCancellation = null;
      _viewer = viewer;
      viewer.addListener(_changed);
      AppLogger.instance.event(
        LogEvents.agentDesktopOperationOk,
        releaseVisible: true,
        fields: {
          'operation': LogValue.token('viewer_create'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      await viewer.open();
      // log-hygiene: ignore bounded reports creation errors; delegate open errors are reported here.
    } catch (error) {
      if (_viewer != null) _failure(error, watch.elapsed);
      if (!_disposed && fence == _fence) {
        _fence++;
        _state = error is TimeoutException
            ? DesktopViewerState.unknown
            : DesktopViewerState.failed;
        _changed();
      }
    } finally {
      if (identical(_creationCancellation, cancellation)) {
        _creationCancellation = null;
      }
    }
  }

  void _cancelCreation() {
    final cancellation = _creationCancellation;
    if (cancellation == null) return;
    _creationCancellation = null;
    _opening = null;
    cancellation.completeError(
      const AsyncOperationCancelledException('desktop_retired'),
    );
  }

  @override
  Future<void> takeOver({required bool confirmed}) async {
    final viewer = _viewer;
    if (viewer != null) await viewer.takeOver(confirmed: confirmed);
  }

  @override
  Future<void> handBack() async {
    final viewer = _viewer;
    if (viewer != null) await viewer.handBack();
  }

  @override
  Future<void> send(Uint8List bytes) async {
    final viewer = _viewer;
    if (viewer != null) await viewer.send(bytes);
  }

  @override
  Future<void> receive(Future<void> Function(Uint8List) paint) async {
    final viewer = _viewer;
    if (viewer != null) await viewer.receive(paint);
  }

  @override
  void renderFailed(Object error) => _viewer?.renderFailed(error);
  @override
  void suspend({required bool locked}) {
    _fence++;
    _cancelCreation();
    _surface = Object();
    _state = locked ? DesktopViewerState.locked : DesktopViewerState.paused;
    _viewer?.suspend(locked: locked);
    _changed();
  }

  @override
  void close() {
    _fence++;
    _cancelCreation();
    _surface = Object();
    _viewer?.close();
    _state = DesktopViewerState.disconnected;
    _changed();
  }

  @override
  void dispose() {
    _disposed = true;
    _fence++;
    _cancelCreation();
    _viewer?.removeListener(_changed);
    _viewer?.dispose();
    super.dispose();
  }
}
