// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Session;

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'bounded_postgrest.dart' show BoundedRemoteTimeout;
import 'sync_log.dart';

/// One admitted attachment phase, including its transport and continuations.
/// A retired phase retains this exact authority even after its owner reopens.
final class AttachmentSyncOperation {
  AttachmentSyncOperation(this._ownerIsCurrent, this._runId, [this._syncIsOff]);

  static const _zoneKey = #attachmentSyncOperation;
  static const _stopBudget = Duration(seconds: 2);
  static const cancelled = AsyncOperationCancelledException(
    'attachment_phase_retired',
  );

  static AttachmentSyncOperation? get current =>
      Zone.current[_zoneKey] as AttachmentSyncOperation?;

  final bool Function() _ownerIsCurrent;
  final String? _runId;
  final Future<bool> Function()? _syncIsOff;
  String? get runId => _runId;
  final cancelToken = CancelToken();
  final _transports = <CancelToken>{};
  final _settled = Completer<void>();
  final _abandoned = Completer<void>();
  ({
    int generation,
    bool Function() sessionIsCurrent,
    Future<int> Function() read,
    void Function() release,
  })?
  _verifiedGeneration;
  Future<void>? _stopping;
  bool _cancelled = false;

  bool get isCurrent =>
      !_cancelled &&
      !_settled.isCompleted &&
      _ownerIsCurrent() &&
      (_verifiedGeneration?.sessionIsCurrent() ?? true);
  bool get isStopping => _stopping != null;

  static bool matchesSession(Session? captured, Session? current) =>
      captured?.user.id == current?.user.id &&
      captured?.accessToken == current?.accessToken;

  static void requireCurrent() {
    if (current?.isCurrent == false) throw cancelled;
  }

  /// Retires the phase between two sends once device sync is off. Work outside
  /// a sync cycle, such as deleting every cloud file, has no such check.
  static Future<void> requireSyncOn({bool uploadsHeld = false}) async {
    requireCurrent();
    if (uploadsHeld || (await current?._syncIsOff?.call() ?? false)) {
      current?._cancel();
    }
    requireCurrent();
  }

  /// Retains the first successful probe's session and generation for this
  /// phase. A later probe cannot give this phase a different generation.
  bool retainVerifiedResetGeneration({
    required int generation,
    required bool Function() sessionIsCurrent,
    required Future<int> Function() read,
    required void Function() release,
  }) {
    if (!identical(current, this) || !isCurrent) throw cancelled;
    final previous = _verifiedGeneration;
    if (previous != null) {
      if (previous.generation != generation) throw cancelled;
      return false;
    }
    _verifiedGeneration = (
      generation: generation,
      sessionIsCurrent: sessionIsCurrent,
      read: read,
      release: release,
    );
    return true;
  }

  Future<int>? readVerifiedResetGeneration() {
    if (!identical(current, this) || !isCurrent) throw cancelled;
    return _verifiedGeneration?.read();
  }

  void _releaseVerifiedGeneration() {
    final verified = _verifiedGeneration;
    _verifiedGeneration = null;
    verified?.release();
  }

  static void reportCancellation(String? runId) {
    AppLogger.instance.event(
      LogEvents.performanceBoundedOperationCancelled,
      fields: {
        'stage': LogValue.token('attachment_phase'),
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
      },
      error: cancelled,
    );
  }

  void Function() bindTransport(CancelToken token) {
    requireCurrent();
    _transports.add(token);
    return () => _transports.remove(token);
  }

  /// The current probe has finished transferring. Its existing auth evidence
  /// can now belong to a separately claimed departure without self-joining.
  void handOffToAuthDeparture() {
    requireCurrent();
    _cancelled = true;
    _releaseVerifiedGeneration();
    _settled.complete();
    _abandoned.complete();
  }

  Future<void> outsideTransfer(Future<void> Function() work) =>
      runZoned(work, zoneValues: {_zoneKey: null});

  Future<T> run<T>(Future<T> Function() work) {
    final running = runZoned(() async {
      try {
        requireCurrent();
        final result = await work();
        requireCurrent();
        return result;
      } on BoundedRemoteTimeout {
        // A request deadline can settle before the departure budget expires.
        // Preserve the request's typed outcome for the cycle caller.
        rethrow;
      } on Object {
        // The phase caller owns the terminal failure or cancellation receipt.
        requireCurrent();
        rethrow;
      } finally {
        if (!_settled.isCompleted) _settled.complete();
        _releaseVerifiedGeneration();
      }
    }, zoneValues: {_zoneKey: this});
    return Future.any([
      running,
      _abandoned.future.then<T>((_) => throw cancelled),
    ]);
  }

  Future<void> stop() => stopAll([this]) ?? Future<void>.value();

  static Future<void>? stopAll(Iterable<AttachmentSyncOperation> operations) {
    final waiting = <Future<void>>{};
    final stopping = <AttachmentSyncOperation>[];
    for (final operation in operations) {
      if (operation._settled.isCompleted) continue;
      final pending = operation._stopping;
      if (pending != null) {
        waiting.add(pending);
      } else {
        operation._cancel();
        stopping.add(operation);
      }
    }
    if (stopping.isNotEmpty) {
      final deadline = _waitForSafeStop(stopping);
      for (final operation in stopping) {
        operation._stopping = deadline;
      }
      waiting.add(deadline);
    }
    if (waiting.isEmpty) return null;
    return Future.wait(waiting).then((_) {});
  }

  void _cancel() {
    _cancelled = true;
    _releaseVerifiedGeneration();
    cancelToken.cancel(cancelled);
    for (final transport in _transports.toList()) {
      transport.cancel(cancelled);
    }
  }

  static Future<void> _waitForSafeStop(
    List<AttachmentSyncOperation> operations,
  ) async {
    final settled = await boundedOr(
      Future.wait(
        operations.map((operation) => operation._settled.future),
      ).then((_) => true),
      fallback: false,
      within: _stopBudget,
      onFailure: LogEvents.syncCycleTimedOut,
      fields: {
        'step': LogValue.token('attachment_departure'),
        'runRef': LogValue.ref(SyncLog.runRef(operations.first.runId)),
        'count': LogValue.count(operations.length),
        'budget': LogValue.elapsed(_stopBudget),
      },
    );
    if (!settled) {
      for (final operation in operations) {
        if (!operation._settled.isCompleted) operation._abandoned.complete();
      }
    }
  }
}
