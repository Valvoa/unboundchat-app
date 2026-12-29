// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;

import '../../../../features/hermes/hermes_media.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../hermes_relay_media.dart';
import '../../hermes_relay_reachability.dart';
import '../../hermes_relay_session.dart' show HermesRelaySessionFailure;
import 'relay_session_context.dart';

/// Owns media admission, active leases, cancellation retries and shutdown.
/// Shared session state is read live through [RelaySessionContext].
final class HermesMediaTransferCoordinator {
  HermesMediaTransferCoordinator({
    required RelaySessionContext context,
    required Future<({MediaCancelPass outcome, Duration? retryAfter})>
    Function()
    runCancellations,
    required HermesRelayTimerFactory timerFactory,
    required Duration failureSummaryInterval,
  }) : _context = context,
       _runCancellations = runCancellations,
       _timer = timerFactory,
       mediaCancelStreak = HermesFailureStreak(
         now: context.now,
         summaryInterval: failureSummaryInterval,
       );

  final RelaySessionContext _context;
  final Future<({MediaCancelPass outcome, Duration? retryAfter})> Function()
  _runCancellations;
  final HermesRelayTimerFactory _timer;
  int _activeMediaTransfers = 0;
  final List<Completer<void>> _mediaTransferWaiters = [];
  final Map<int, HermesMediaReadLease> mediaReadLeases = {};
  final Map<int, HermesMediaWriteOperation> mediaWriteOperations = {};
  final Map<int, InboundMediaAttempt> attempts = {};
  final Map<int, String> mediaReadGateways = {};
  StreamSubscription<Set<String>>? mediaCancelSubscription;
  Set<String> mediaCancelGateways = {};
  Future<void>? _mediaCancelWork;
  Timer? _mediaCancelTimer;
  int _mediaCancelAttempt = 0;
  final HermesFailureStreak mediaCancelStreak;

  void startMediaCancellationWatch() {
    final repository = _context.repository;
    if (_context.disposed ||
        mediaCancelSubscription != null ||
        repository is! HermesMediaTransferRepository) {
      return;
    }
    mediaCancelSubscription = (repository as HermesMediaTransferRepository)
        .watchMediaCancellationGatewayIds()
        .listen(
          (ids) {
            // Every pass rewrites its rows, so this stream re-emits the same
            // set after each attempt; only a newly affected gateway is fresh
            // work that may skip the current backoff.
            final added = ids.difference(mediaCancelGateways).isNotEmpty;
            mediaCancelGateways = ids;
            if (added && _mediaCancelWork == null) {
              _mediaCancelTimer?.cancel();
              _mediaCancelTimer = null;
              _mediaCancelAttempt = 0;
            }
            scheduleMediaCancellations(Duration.zero);
          },
          onError: (Object error, StackTrace stack) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.syncHermesSessionTimedOut
                  : LogEvents.syncHermesSessionDegraded,
              fields: asyncFailureFields(
                error,
                source: 'hermes_relay_media_session',
                operation: 'start_media_cancellation_watch',
                category: 'sync',
              ),
            );

            for (final state in _context.gateways) {
              state.lastFailure = HermesRelaySessionFailure.remoteWork;
            }
          },
        );
  }

  void scheduleMediaCancellations(Duration delay) {
    if (_context.disposed ||
        _context.mediaAccountUnavailable ||
        _context.liveSuspended ||
        mediaCancelGateways.isEmpty ||
        _mediaCancelTimer != null ||
        _mediaCancelWork != null) {
      return;
    }
    _mediaCancelTimer = _timer(delay, () {
      _mediaCancelTimer = null;
      if (_context.disposed ||
          _context.mediaAccountUnavailable ||
          _context.liveSuspended) {
        return;
      }
      late final Future<void> work;
      ({MediaCancelPass outcome, Duration? retryAfter}) result = (
        outcome: MediaCancelPass.unsettled,
        retryAfter: null,
      );
      work = _context.track(
        _runCancellations().then((value) => result = value).whenComplete(() {
          if (identical(_mediaCancelWork, work)) _mediaCancelWork = null;
          scheduleMediaCancellations(
            _nextMediaCancelDelay(result.outcome, result.retryAfter),
          );
        }),
      );
      _mediaCancelWork = work;
    });
  }

  /// Cancellation debt the relay cannot settle yet (a 202 still fencing, a
  /// throttled or unreachable relay) used to be retried
  /// every second for the whole app lifetime: three requests and two row
  /// writes a second, enough to exhaust the relay's per-client rate budget
  /// on its own. Unsettled passes now back off to the unreachable cap.
  Duration _nextMediaCancelDelay(
    MediaCancelPass outcome,
    Duration? retryAfter,
  ) {
    const cadence = Duration(seconds: 1);
    switch (outcome) {
      case MediaCancelPass.idle:
        return cadence;
      case MediaCancelPass.settled:
        _mediaCancelAttempt = 0;
        mediaCancelStreak.recordSuccess();
        return cadence;
      case MediaCancelPass.unsettled:
        return hermesRelayBackoffDelay(
          schedule: const [cadence],
          attempt: _mediaCancelAttempt++,
          extended: true,
          // Cancellation mutations retain their own rate limit even when
          // read-only reconnect probes use a shorter outage cadence.
          cap: const Duration(minutes: 5),
          retryAfter: retryAfter,
        );
    }
  }

  Future<T> withMediaTransfer<T>(Future<T> Function() work) async {
    while (!_context.disposed && _activeMediaTransfers >= 2) {
      final waiter = Completer<void>();
      _mediaTransferWaiters.add(waiter);
      await waiter.future;
    }
    _context.verifyIdentity();
    if (_context.disposed || _context.mediaAccountUnavailable) {
      throw StateError('Media session is closed');
    }
    _activeMediaTransfers++;
    try {
      return await work();
    } finally {
      _activeMediaTransfers--;
      if (_mediaTransferWaiters.isNotEmpty) {
        _mediaTransferWaiters.removeAt(0).complete();
      }
    }
  }

  void stopGatewayMedia(String gatewayId) {
    final owner = _context.relay;
    if (owner is HermesRelayMediaTransportOwner) {
      (owner as HermesRelayMediaTransportOwner).media.requestStop(
        gatewayId: gatewayId,
      );
    }
    for (final entry in mediaReadGateways.entries.toList()) {
      if (entry.value == gatewayId) {
        mediaReadLeases[entry.key]?.requestCancel();
        mediaWriteOperations[entry.key]?.requestCancel();
      }
    }
  }

  Future<void> joinIncomingMediaResponses() async {
    final owner = _context.relay;
    if (owner is HermesRelayMediaTransportOwner) {
      final transport = (owner as HermesRelayMediaTransportOwner).media;
      if (transport is HermesRelayMediaResponseSettlement) {
        await (transport as HermesRelayMediaResponseSettlement)
            .joinIncomingResponses();
      }
    }
  }

  void suspendCancellationRetry() {
    _mediaCancelTimer?.cancel();
    _mediaCancelTimer = null;
  }

  void stopMedia() {
    _mediaCancelTimer?.cancel();
    mediaCancelGateways = {};
    final owner = _context.relay;
    if (owner is HermesRelayMediaTransportOwner) {
      (owner as HermesRelayMediaTransportOwner).media.requestStop();
    }
    for (final writer in mediaWriteOperations.values.toList()) {
      writer.requestCancel();
    }
    for (final lease in mediaReadLeases.values.toList()) {
      lease.requestCancel();
    }
    for (final waiter in _mediaTransferWaiters) {
      waiter.complete();
    }
    _mediaTransferWaiters.clear();
  }
}

enum MediaCancelPass {
  /// Nothing reached the relay (no ready gateway, nothing claimable).
  idle,

  /// The relay answered and every claimed cancellation resolved.
  settled,

  /// A request failed or a claim is still unresolved; back off.
  unsettled,
}

/// The exact receipt attempt, including the time before HTTP response headers.
final class InboundMediaAttempt {
  final CancelToken cancel = CancelToken();
  final Completer<void> stopped = Completer<void>();
  bool active = true;

  void stop() {
    active = false;
    if (!cancel.isCancelled) cancel.cancel('receipt owner stopped');
    if (!stopped.isCompleted) stopped.complete();
  }
}
