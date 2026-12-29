// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart' show DioException, DioExceptionType;

import '../../../../core/database/tables.dart' show HermesOutboxReasonCode;
import '../../../../features/hermes/hermes_messenger.dart';
import '../../../../features/hermes/hermes_media.dart';
import '../../../../features/hermes/store/hermes_outbox_hold_observer.dart';
import '../../../../services/sync/sync_identity_guard.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../hermes_relay_client.dart';
import '../../hermes_relay_protocol.dart';
import '../../hermes_relay_reachability.dart';
import '../../hermes_relay_wire.dart';
import '../../hermes_transfer_admission.dart';
import 'gateway_session.dart';
import 'hermes_outbox_trace.dart';
import 'relay_session_context.dart';

/// Owns outbox watches, claims, send concurrency and retry scheduling.
/// Shared session state is read live through [RelaySessionContext].
final class HermesOutboxPump {
  HermesOutboxPump({
    required RelaySessionContext context,
    required List<Duration> retryDelays,
    required int maxConcurrentCalls,
    required HermesAccountAuthority accountAuthority,
    required HermesRelayTimerFactory timerFactory,
    required bool Function() verifyFailureOwnership,
    required Future<void> Function(GatewaySession) driveConversationMutations,
    required Future<void> Function(GatewaySession, Object) handleWorkFailure,
    required bool Function(GatewaySession, Object) noteGatewayTransportFailure,
    required void Function(GatewaySession) scheduleReconnect,
    required HermesTransferAttempt Function(
      HermesOutboxAttemptFence,
      GatewaySession,
      void Function(),
    )
    beginTransferAttempt,
    required Future<void> Function(
      HermesOutboxAttemptFence,
      GatewaySession,
      HermesMediaTransfer, {
      required void Function(HermesMediaTransfer) onPrepared,
      required void Function(HermesRichAdmission) onAdmission,
      required void Function(HermesMediaRemoteStartReceipt?)
      onUploadReadinessLost,
    })
    sendMediaOutbox,
    required Future<bool> Function(
      HermesOutboxAttemptFence,
      HermesOutboxOutcome,
    )
    finishLoggedOutboxAttempt,
    required bool Function(Object) isAccountDeleting,
    required bool Function(Object) handleAuthorizationRejection,
    required Future<bool> Function(Object, {Iterable<String> knownGatewayIds})
    handleAccountDeleting,
    required Future<void> Function({
      required String gatewayId,
      required String channelId,
      required bool archived,
    })
    recordChannelLoss,
    required Future<void> Function() nudgeTopology,
    required Future<void> Function(Object) handlePeriodicTopologyFailure,
  }) : _context = context,
       _outboxRetryDelays = List.unmodifiable(retryDelays),
       _maxConcurrentOutboxCalls = maxConcurrentCalls,
       _accountAuthority = accountAuthority,
       _timer = timerFactory,
       _verifyFailureOwnership = verifyFailureOwnership,
       _driveConversationMutations = driveConversationMutations,
       _handleWorkFailure = handleWorkFailure,
       _noteGatewayTransportFailure = noteGatewayTransportFailure,
       _scheduleReconnect = scheduleReconnect,
       _beginTransferAttempt = beginTransferAttempt,
       _sendMediaOutbox = sendMediaOutbox,
       _finishLoggedOutboxAttempt = finishLoggedOutboxAttempt,
       _isAccountDeleting = isAccountDeleting,
       _handleAuthorizationRejection = handleAuthorizationRejection,
       _handleAccountDeleting = handleAccountDeleting,
       _recordChannelLoss = recordChannelLoss,
       _nudgeTopology = nudgeTopology,
       _handlePeriodicTopologyFailure = handlePeriodicTopologyFailure;

  bool get _usesProtocolV2 => (_context.protocol?.protocolVersion ?? 0) >= 2;

  final RelaySessionContext _context;
  final bool Function() _verifyFailureOwnership;
  final Future<void> Function(GatewaySession) _driveConversationMutations;
  final Future<void> Function(GatewaySession, Object) _handleWorkFailure;
  final bool Function(GatewaySession, Object) _noteGatewayTransportFailure;
  final void Function(GatewaySession) _scheduleReconnect;
  final HermesTransferAttempt Function(
    HermesOutboxAttemptFence,
    GatewaySession,
    void Function(),
  )
  _beginTransferAttempt;
  final Future<void> Function(
    HermesOutboxAttemptFence,
    GatewaySession,
    HermesMediaTransfer, {
    required void Function(HermesMediaTransfer) onPrepared,
    required void Function(HermesRichAdmission) onAdmission,
    required void Function(HermesMediaRemoteStartReceipt?)
    onUploadReadinessLost,
  })
  _sendMediaOutbox;
  final Future<bool> Function(HermesOutboxAttemptFence, HermesOutboxOutcome)
  _finishLoggedOutboxAttempt;
  final bool Function(Object) _isAccountDeleting;
  final bool Function(Object) _handleAuthorizationRejection;
  final Future<bool> Function(Object, {Iterable<String> knownGatewayIds})
  _handleAccountDeleting;
  final Future<void> Function({
    required String gatewayId,
    required String channelId,
    required bool archived,
  })
  _recordChannelLoss;
  final Future<void> Function() _nudgeTopology;
  final Future<void> Function(Object) _handlePeriodicTopologyFailure;

  final List<Duration> _outboxRetryDelays;
  final int _maxConcurrentOutboxCalls;
  final HermesAccountAuthority _accountAuthority;
  final HermesRelayTimerFactory _timer;
  // Live calls are owned per outbox row; each row's live call holds one slot.
  // A retry waiting for its row's earlier call to settle holds none.
  final Map<int, Future<void>> _activeOutboxRowSends = {};
  int _occupiedOutboxSlots = 0;
  StreamSubscription<Set<String>>? _outboxSubscription;
  Timer? _outboxTimer;
  Timer? _hostedWriteWaitTimer;
  Future<void>? _outboxPumpWork;
  Completer<Set<String>>? _initialOutboxGatewayIdsRead;
  bool _outboxRerun = false;
  Future<void> Function()? _pendingHoldObservation;
  bool _observingHolds = false;
  int _holdObservationRevision = 0;
  Set<String> _outboxGatewayIds = const {};
  final Set<int> _staleAdmissionRetries = {};
  final Map<String, int> _outboxConnectionRevisions = {};
  final Set<String> _waitingOutboxGatewayIds = {};

  Future<void> startWatch() async {
    final automaticGateways = _context.repository
        .watchAutomaticOutboxGatewayIds();
    final initialAutomaticGateways = Completer<Set<String>>();
    _initialOutboxGatewayIdsRead = initialAutomaticGateways;
    _outboxSubscription = automaticGateways.listen(
      (ids) {
        _outboxGatewayIds = ids;
        if (!initialAutomaticGateways.isCompleted) {
          initialAutomaticGateways.complete(ids);
          return;
        }
        unawaited(requestOutboxPass());
      },
      // log-hygiene: ignore RelaySessionContext.reportError delegates to HermesRelaySession._reportSessionError, which emits the existing session event
      onError: (Object error, StackTrace stackTrace) {
        _context.reportError(error, 'outbox_gateway_watch');
        if (!initialAutomaticGateways.isCompleted) {
          initialAutomaticGateways.completeError(error, stackTrace);
        }
      },
      onDone: () {
        if (!initialAutomaticGateways.isCompleted) {
          initialAutomaticGateways.completeError(
            StateError('automatic outbox gateway stream closed'),
          );
        }
      },
    );
    _outboxGatewayIds = await initialAutomaticGateways.future;
    if (identical(_initialOutboxGatewayIdsRead, initialAutomaticGateways)) {
      _initialOutboxGatewayIdsRead = null;
    }
  }

  void stop() {
    _holdObservationRevision++;
    _pendingHoldObservation = null;
    _outboxTimer?.cancel();
    _outboxTimer = null;
    _hostedWriteWaitTimer?.cancel();
    _hostedWriteWaitTimer = null;
    _outboxRerun = false;
    _outboxGatewayIds = const {};
    final initialOutboxGatewayIdsRead = _initialOutboxGatewayIdsRead;
    if (initialOutboxGatewayIdsRead != null &&
        !initialOutboxGatewayIdsRead.isCompleted) {
      initialOutboxGatewayIdsRead.complete(const {});
    }
    _initialOutboxGatewayIdsRead = null;
  }

  Future<void>? cancelSubscription() => _outboxSubscription?.cancel();

  bool get watching => _outboxSubscription != null;

  bool waitingForGateway(String gatewayId) =>
      _waitingOutboxGatewayIds.contains(gatewayId);

  Future<void> resumeConnectedOutbox(
    GatewaySession state, {
    bool newSignal = true,
  }) async {
    if (_context.disposed || state.retired || !_verifyFailureOwnership()) {
      return;
    }
    if (newSignal) _waitingOutboxGatewayIds.remove(state.gatewayId);
    final repository = _context.repository;
    if (repository is! HermesOutboxConnectionRecovery) return;
    if (newSignal) {
      _outboxConnectionRevisions[state.gatewayId] =
          (_outboxConnectionRevisions[state.gatewayId] ?? 0) + 1;
    }
    await (repository as HermesOutboxConnectionRecovery).resumeWaitingOutbox(
      state.gatewayId,
    );
  }

  Future<void> wakeConnectedOutbox(
    GatewaySession state, {
    Future<void> Function()? scanConversationMutations,
  }) => _context.trackGatewayWork(
    state,
    (scanConversationMutations?.call() ??
            resumeConnectedOutbox(
              state,
            ).then<void>((_) => _driveConversationMutations(state)))
        .then<void>(
          (_) => requestOutboxPass(),
          onError: (Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.syncHermesSessionTimedOut
                  : LogEvents.syncHermesSessionDegraded,
              fields: asyncFailureFields(
                error,
                source: 'hermes_relay_outbox',
                operation: 'wake_connected_outbox',
                category: 'sync',
              ),
            );
            return _handleWorkFailure(state, error);
          },
        ),
  );

  void _parkUnreachableOutbox(GatewaySession state, Object error) {
    if (_context.disposed ||
        state.retired ||
        !identical(_context.gateway!(state.gatewayId), state)) {
      return;
    }
    // The gateway's cheap, growing probe delay owns the outage. A message's
    // reset retry count must not turn into one content request every second.
    _waitingOutboxGatewayIds.add(state.gatewayId);
    if (_noteGatewayTransportFailure(state, error)) {
      _scheduleReconnect(state);
    }
  }

  Future<void> requestOutboxPass() {
    if (_context.disposed) return Future.value();
    if (_context.mediaAccountUnavailable) {
      _scheduleHoldObservation(_newHoldPass());
      return Future.value();
    }
    _outboxRerun = true;
    final active = _outboxPumpWork;
    if (active != null) return active;
    late final Future<void> work;
    work = _context.track(
      _driveOutbox().whenComplete(() {
        if (identical(_outboxPumpWork, work)) {
          _outboxPumpWork = null;
          if (_outboxRerun && !_context.disposed) {
            unawaited(requestOutboxPass());
          }
        }
      }),
    );
    _outboxPumpWork = work;
    return work;
  }

  HermesOutboxHoldPass _newHoldPass() {
    final revision = ++_holdObservationRevision;
    return HermesOutboxHoldPass(
      () => !_context.disposed && _holdObservationRevision == revision,
    );
  }

  void _scheduleHoldObservation(
    HermesOutboxHoldPass pass, {
    Map<String, GatewaySession> expectedStates = const {},
    String? gatewayId,
  }) {
    final repository = _context.repository;
    if (!pass.isCurrent() || repository is! HermesOutboxHoldDiagnostics) return;
    _pendingHoldObservation = () async {
      if (!pass.isCurrent()) return;
      await pass.run(
        () => (repository as HermesOutboxHoldDiagnostics).observeOutboxHolds(
          legacyPump: true,
          gatewayId: gatewayId,
          pumpGate: (gatewayId, channelId) =>
              _pumpHoldGate(gatewayId, channelId, expectedStates[gatewayId]),
        ),
      );
    };
    if (_observingHolds) return;
    _observingHolds = true;
    scheduleMicrotask(() => unawaited(_observeScheduledHolds()));
  }

  Future<void> _observeScheduledHolds() async {
    try {
      var observe = _pendingHoldObservation;
      while (observe != null) {
        _pendingHoldObservation = null;
        await observe();
        observe = _pendingHoldObservation;
      }
    } finally {
      _observingHolds = false;
    }
  }

  HermesOutboxHoldGate? _pumpHoldGate(
    String gatewayId,
    String channelId,
    GatewaySession? expectedState,
  ) {
    if (_context.mediaAccountUnavailable) {
      return HermesOutboxHoldGate.accountUnavailable;
    }
    if (_hostedWriteWaitActive()) return HermesOutboxHoldGate.accountWriteLimit;
    if (_maxConcurrentOutboxCalls <= _occupiedOutboxSlots) {
      return HermesOutboxHoldGate.capacity;
    }
    if (_context.gatewayUnavailable!(gatewayId)) {
      return HermesOutboxHoldGate.gatewayUnavailable;
    }
    final currentState = _context.gateway!(gatewayId);
    final state = expectedState ?? currentState;
    if (state == null) return HermesOutboxHoldGate.gatewayMissing;
    if (state.retired) return HermesOutboxHoldGate.gatewayRetired;
    if (_waitingOutboxGatewayIds.contains(gatewayId)) {
      return HermesOutboxHoldGate.gatewayParked;
    }
    if (!state.outboxReady) return HermesOutboxHoldGate.outboxNotReady;
    if (!state.optionalEnrichmentReady) {
      return HermesOutboxHoldGate.enrichmentNotReady;
    }
    if (expectedState != null && !identical(currentState, expectedState)) {
      return HermesOutboxHoldGate.ownerChanged;
    }
    if (state.serial.busy && state.mediaSendIsCurrent?.call() != true) {
      return HermesOutboxHoldGate.serialBusy;
    }
    return null;
  }

  Future<void> _driveOutbox() async {
    while (!_context.disposed &&
        !_context.mediaAccountUnavailable &&
        _outboxRerun) {
      _outboxRerun = false;
      _outboxTimer?.cancel();
      _outboxTimer = null;
      final holdPass = _newHoldPass();
      final expectedStates = <String, GatewaySession>{};
      if (_holdForHostedWriteWait()) {
        _scheduleHoldObservation(holdPass);
        return;
      }
      var slots = _maxConcurrentOutboxCalls - _occupiedOutboxSlots;
      if (slots <= 0) {
        _scheduleHoldObservation(holdPass);
        return;
      }
      DateTime? nextWakeAt;
      for (final gatewayId in _outboxGatewayIds) {
        if (_context.disposed || slots <= 0) break;
        if (_context.gatewayUnavailable!(gatewayId)) {
          continue;
        }
        final state = _context.gateway!(gatewayId);
        if (state == null ||
            state.retired ||
            _waitingOutboxGatewayIds.contains(gatewayId) ||
            !state.outboxReady ||
            !state.optionalEnrichmentReady) {
          continue;
        }
        final availableSlots = slots;
        Future<_OutboxGateResult> claim() async {
          if (_context.disposed ||
              _context.mediaAccountUnavailable ||
              _hostedWriteWaitActive() ||
              state.retired ||
              _waitingOutboxGatewayIds.contains(gatewayId) ||
              !state.outboxReady ||
              !state.optionalEnrichmentReady ||
              !identical(_context.gateway!(gatewayId), state) ||
              _context.gatewayUnavailable!(gatewayId)) {
            expectedStates[gatewayId] = state;
            return const _OutboxGateResult();
          }
          _context.verifyIdentity();
          final batch = await holdPass.run(
            () => runZoned(
              () => _context.repository.claimEligibleOutboxAttempts(
                gatewayId,
                maxAttempts: availableSlots,
                excludedChannelIds: const {},
              ),
              // The store leaves rows with a live call unclaimed.
              zoneValues: {
                #hermesOutboxLiveRows: Set<int>.of(_activeOutboxRowSends.keys),
              },
            ),
          );
          if (_context.disposed ||
              _context.mediaAccountUnavailable ||
              _hostedWriteWaitActive() ||
              state.retired ||
              _waitingOutboxGatewayIds.contains(gatewayId) ||
              !state.outboxReady ||
              !state.optionalEnrichmentReady ||
              !identical(_context.gateway!(gatewayId), state) ||
              _context.gatewayUnavailable!(gatewayId)) {
            await _releaseUnsentOutboxAttempts(batch.attempts);
            return _OutboxGateResult(nextWakeAt: batch.nextWakeAt);
          }
          _context.verifyIdentity();
          var started = 0;
          for (final attempt in batch.attempts) {
            final id = attempt.outboxId;
            // A row claimed again during its call (a store that ignores the
            // live rows) waits without a slot until that call settles, then
            // releases the claim through its
            // fence: a later cancel or receipt wins, and the next pass
            // re-checks what is due. One row never holds more than one slot.
            final earlier = _activeOutboxRowSends[id];
            final ownsSlot = earlier == null;
            final settled = Completer<void>();
            if (ownsSlot) _occupiedOutboxSlots++;
            unawaited(
              _context.track(
                (earlier == null
                        ? _sendOutboxAttempt(attempt, state)
                        : earlier.then(
                            (_) => _releaseUnsentOutboxAttempts([
                              attempt,
                            ], reason: 'row_call_settled'),
                          ))
                    .whenComplete(() {
                      if (ownsSlot) _occupiedOutboxSlots--;
                      settled.complete();
                      if (identical(
                        _activeOutboxRowSends[id],
                        settled.future,
                      )) {
                        _activeOutboxRowSends.remove(id);
                      }
                      if (!_context.disposed) unawaited(requestOutboxPass());
                    }),
              ),
            );
            _activeOutboxRowSends[id] = settled.future;
            if (ownsSlot) started++;
          }
          return _OutboxGateResult(
            started: started,
            nextWakeAt: batch.nextWakeAt,
          );
        }

        final gateResult = await _claimAlongsideIncomingMedia(
          state,
          holdPass,
          claim,
        );
        if (_context.disposed || _context.mediaAccountUnavailable) {
          _scheduleHoldObservation(holdPass, expectedStates: expectedStates);
          return;
        }
        nextWakeAt = _earlierOutboxWake(nextWakeAt, gateResult.nextWakeAt);
        slots -= gateResult.started;
      }
      _scheduleOutboxWake(nextWakeAt);
      _scheduleHoldObservation(holdPass, expectedStates: expectedStates);
    }
    if (_context.mediaAccountUnavailable) {
      _scheduleHoldObservation(_newHoldPass());
    }
  }

  Future<_OutboxGateResult> _claimAlongsideIncomingMedia(
    GatewaySession state,
    HermesOutboxHoldPass pass,
    Future<_OutboxGateResult> Function() operation,
  ) async {
    // Topology/adoption must still serialize with a claimed send. Only an
    // already validated inbound media owner may let that send run alongside it.
    // Cache the claim: its queued gate entry may run after media has settled.
    Future<_OutboxGateResult>? claimed;
    Future<_OutboxGateResult> once() => claimed ??= operation();
    final mediaReady = Completer<void>();
    state.mediaSendWaiters.add(mediaReady);
    final wasBusy = state.serial.busy;
    final queued = state.serial.run(once);
    if (state.mediaSendIsCurrent?.call() == true) {
      mediaReady.complete();
    } else if (wasBusy) {
      // Queue the claim first. Only observe while it is still waiting.
      _scheduleHoldObservation(
        HermesOutboxHoldPass(() => claimed == null && pass.isCurrent()),
        expectedStates: {state.gatewayId: state},
        gatewayId: state.gatewayId,
      );
    }
    try {
      return await Future.any([
        queued,
        mediaReady.future.then(
          (_) => state.mediaSendIsCurrent?.call() == true ? once() : queued,
        ),
      ]);
    } finally {
      state.mediaSendWaiters.remove(mediaReady);
      if (!mediaReady.isCompleted) mediaReady.complete();
    }
  }

  Future<void> _sendOutboxAttempt(
    HermesOutboxAttemptFence attempt,
    GatewaySession state,
  ) async {
    final trace = HermesOutboxTrace(
      attempt,
      _context.protocol?.protocolVersion ?? 1,
    );
    await runZoned(() async {
      var readinessChanged = false;
      try {
        await withHermesTransferAttempt(
          _beginTransferAttempt(attempt, state, () => readinessChanged = true),
          () => _sendAdmittedOutboxAttempt(
            attempt,
            state,
            () => readinessChanged,
          ),
        );
      } catch (error) {
        trace.error = error;
        if (trace.outcome != 'ok') trace.reason = 'local_work_failed';
        rethrow;
      } finally {
        trace.complete();
      }
    }, zoneValues: {outboxTraceKey: trace});
  }

  Future<void> _sendAdmittedOutboxAttempt(
    HermesOutboxAttemptFence attempt,
    GatewaySession state,
    bool Function() readinessChanged,
  ) async {
    if (attempt.startsRetryCycle) {
      _staleAdmissionRetries.remove(attempt.outboxId);
    }
    HermesRichAdmission? richAdmission;
    HermesMediaTransfer? ownedMedia;
    var uploadReadinessLost = false;
    HermesMediaRemoteStartReceipt? refusedFirstUpload;
    final connectionRevision = _outboxConnectionRevisions[attempt.gatewayId];
    try {
      _context.verifyIdentity();
      if (_context.disposed ||
          _context.mediaAccountUnavailable ||
          state.retired ||
          _waitingOutboxGatewayIds.contains(attempt.gatewayId) ||
          !state.outboxReady ||
          !identical(_context.gateway!(attempt.gatewayId), state) ||
          _context.gatewayUnavailable!(attempt.gatewayId)) {
        await _releaseUnsentOutboxAttempts([attempt]);
        return;
      }
      final mediaRepository = _context.repository;
      if (mediaRepository is HermesMediaTransferRepository) {
        final media = await (mediaRepository as HermesMediaTransferRepository)
            .loadOutboundMedia(attempt.localMessageId);
        _context.verifyIdentity();
        if (media != null) {
          HermesOutboxTrace.current?.kind = 'media';
          ownedMedia = media;
          await _sendMediaOutbox(
            attempt,
            state,
            media,
            onPrepared: (transfer) => ownedMedia = transfer,
            onAdmission: (admission) => richAdmission = admission,
            onUploadReadinessLost: (receipt) {
              uploadReadinessLost = true;
              refusedFirstUpload = receipt;
            },
          );
          return;
        }
      }
      HermesOutboxTrace.current?.kind = 'text';
      final v3 = _context.protocol?.protocolVersion == 3;
      if (v3 && attempt.rootChannelId == null) {
        await _releaseUnsentOutboxAttempts([
          attempt,
        ], reason: 'root_channel_missing');
        return;
      }
      final wireChannelId = v3 ? attempt.rootChannelId! : attempt.channelId;
      final replyTarget = attempt.replyToRelayMessageId;
      if (replyTarget != null && !_usesProtocolV2) {
        await _finishLoggedOutboxAttempt(
          attempt,
          const HermesOutboxOutcome.permanent(
            HermesOutboxReasonCode.remoteRejected,
          ),
        );
        return;
      }
      late final ({String messageId, String eventId, int sequence}) accepted;
      if (_usesProtocolV2) {
        final profile = state.capabilityProfile;
        final relay = _context.relay;
        final HermesRelayMessageAccepted response;
        if (replyTarget != null) {
          if (profile == null ||
              relay is! HermesRelayRichTransport ||
              !profile
                  .effectiveCapabilities(_context.protocol!)
                  .contains(HermesRelayProtocolCapability.replyReferences)) {
            _context.verifyIdentity();
            await _finishLoggedOutboxAttempt(
              attempt,
              const HermesOutboxOutcome.permanent(
                HermesOutboxReasonCode.remoteRejected,
              ),
            );
            return;
          }
          final deviceGeneration = state.deviceGeneration;
          if (deviceGeneration == null) {
            await _finishLoggedOutboxAttempt(
              attempt,
              const HermesOutboxOutcome.permanent(
                HermesOutboxReasonCode.remoteRejected,
              ),
            );
            return;
          }
          final admission = HermesRichAdmission(
            state: state,
            gatewayId: attempt.gatewayId,
            deviceId: state.deviceId,
            deviceGeneration: deviceGeneration,
            capabilityRevision: profile.capabilityRevision,
            deviceLifecycleGeneration: state.deviceLifecycleGeneration,
            topologyRevision: state.topologyRevision,
          );
          richAdmission = admission;
          response = await (relay as HermesRelayRichTransport).submitReply(
            gatewayId: admission.gatewayId,
            deviceId: admission.deviceId,
            deviceGeneration: admission.deviceGeneration,
            capabilityRevision: admission.capabilityRevision!,
            protocol: _context.protocol!,
            action: HermesRelaySendReplyAction(
              channelId: wireChannelId,
              conversationId: v3 ? attempt.channelId : null,
              clientMessageId: attempt.clientMessageId,
              replyToMessageId: replyTarget,
              text: attempt.text,
            ),
          );
        } else {
          final generation = state.deviceGeneration;
          if (generation == null) {
            await _releaseUnsentOutboxAttempts([attempt]);
            return;
          }
          richAdmission = HermesRichAdmission(
            state: state,
            gatewayId: attempt.gatewayId,
            deviceId: state.deviceId,
            deviceGeneration: generation,
            capabilityRevision: profile?.capabilityRevision,
            deviceLifecycleGeneration: state.deviceLifecycleGeneration,
            topologyRevision: state.topologyRevision,
          );
          response = await _context.versionedRelay!.submitAction(
            gatewayId: attempt.gatewayId,
            deviceId: profile == null ? null : state.deviceId,
            deviceGeneration: profile == null ? null : generation,
            capabilityRevision: profile?.capabilityRevision,
            protocol: _context.protocol!,
            action: HermesRelaySendTextAction(
              channelId: wireChannelId,
              conversationId: v3 ? attempt.channelId : null,
              clientMessageId: attempt.clientMessageId,
              text: attempt.text,
            ),
          );
        }
        if (response.gatewayId != attempt.gatewayId ||
            response.channelId != wireChannelId ||
            response.conversationId != (v3 ? attempt.channelId : null) ||
            response.messageId != attempt.clientMessageId) {
          throw const HermesRelayWireException(
            HermesRelayWireFailure.invalidId,
          );
        }
        accepted = (
          messageId: response.messageId,
          eventId: response.eventId,
          sequence: response.sequence,
        );
      } else {
        final response = await _context.relay.submitText(
          gatewayId: attempt.gatewayId,
          channelId: attempt.channelId,
          clientMessageId: attempt.clientMessageId,
          text: attempt.text,
        );
        accepted = (
          messageId: response.messageId,
          eventId: response.eventId,
          sequence: response.sequence,
        );
      }
      if ((_context.disposed &&
              !_context.accountTerminalObserved &&
              !_context.authorityTerminal) ||
          _context.authorizationRejected ||
          _context.authorityAuthorizationRejected) {
        return;
      }
      _context.requireOwnedAuthenticatedPartition!();
      await _finishLoggedOutboxAttempt(
        attempt,
        HermesOutboxOutcome.accepted(
          HermesOutboxAcceptance(
            relayMessageId: accepted.messageId,
            eventId: accepted.eventId,
            sequence: accepted.sequence,
          ),
        ),
      );
      _staleAdmissionRetries.remove(attempt.outboxId);
    } on SyncOwnershipException catch (error) {
      HermesOutboxTrace.current?.error = error;
      HermesOutboxTrace.current?.reason = 'identity_changed';
      unawaited(_context.requestCleanup());
    } on HermesRelayRichResponseWithoutIdentity catch (error) {
      HermesOutboxTrace.current?.error = error;
      HermesOutboxTrace.current?.reason = 'response_owner_changed';
      unawaited(_context.requestCleanup());
    } on HermesRelayTransportException catch (error) {
      final trace = HermesOutboxTrace.current;
      trace?.error = error;
      trace?.statusCode = error.statusCode;
      trace?.reason = 'authorization_or_account_changed';
      if (readinessChanged()) {
        await _releaseUnsentOutboxAttempts([attempt]);
        return;
      }
      if (!_isAccountDeleting(error) && _handleAuthorizationRejection(error)) {
        return;
      }
      if (await _handleAccountDeleting(
        error,
        knownGatewayIds: [attempt.gatewayId],
      )) {
        return;
      }
      final attemptedAdmission = richAdmission;
      if (attemptedAdmission != null && _isStaleRichAdmission(error)) {
        await _recoverStaleRichAdmission(attempt, attemptedAdmission);
        return;
      }
      if (!_verifyFailureOwnership()) return;
      if (_handleAuthorizationRejection(error)) return;
      _noteHostedWriteLimit(error, media: ownedMedia != null);
      final outcome = _transportOutcome(attempt, error);
      if (outcome.kind == HermesOutboxOutcomeKind.topologyLost) {
        HermesOutboxTrace.current?.record(outcome, true);
        await _recordChannelLoss(
          gatewayId: attempt.gatewayId,
          channelId: attempt.channelId,
          archived:
              outcome.reasonCode == HermesOutboxReasonCode.channelArchived,
        );
        unawaited(
          _nudgeTopology().then<void>(
            (_) {},
            onError: (Object topologyError, StackTrace stackTrace) {
              AppLogger.instance.event(
                topologyError is TimeoutException
                    ? LogEvents.syncHermesSessionTimedOut
                    : LogEvents.syncHermesSessionDegraded,
                fields: asyncFailureFields(
                  topologyError,
                  source: 'hermes_relay_outbox',
                  operation: 'send_admitted_outbox_attempt',
                  category: 'sync',
                ),
              );
              return _handlePeriodicTopologyFailure(topologyError);
            },
          ),
        );
        return;
      }
      if (await _finishLoggedOutboxAttempt(attempt, outcome) &&
          !outcome.countsAsAttempt) {
        if (connectionRevision !=
            _outboxConnectionRevisions[attempt.gatewayId]) {
          await resumeConnectedOutbox(state, newSignal: false);
        } else {
          _parkUnreachableOutbox(state, error);
        }
      }
    } on HermesRelayWireException catch (error) {
      HermesOutboxTrace.current?.error = error;
      if (!_verifyFailureOwnership()) return;
      await _finishLoggedOutboxAttempt(
        attempt,
        HermesOutboxOutcome.temporary(
          reasonCode: HermesOutboxReasonCode.malformedSuccess,
          retryAt: localRetryAt(attempt),
        ),
      );
    } on Object catch (error) {
      HermesOutboxTrace.current?.error = error;
      if (!_verifyFailureOwnership()) return;
      if (readinessChanged()) {
        await _releaseUnsentOutboxAttempts([attempt]);
        return;
      }
      final unreachable =
          classifyHermesRelayFailure(error) ==
          HermesRelayFailureClass.reachability;
      final reason = switch (error) {
        TimeoutException() ||
        DioException(
          type: DioExceptionType.connectionTimeout ||
              DioExceptionType.sendTimeout ||
              DioExceptionType.receiveTimeout,
        ) => HermesOutboxReasonCode.timedOut,
        _ => HermesOutboxReasonCode.networkUnavailable,
      };
      final retained = await _finishLoggedOutboxAttempt(
        attempt,
        HermesOutboxOutcome.temporary(
          reasonCode: reason,
          retryAt: localRetryAt(attempt),
          countsAsAttempt: !unreachable,
        ),
      );
      if (unreachable && retained) {
        if (connectionRevision !=
            _outboxConnectionRevisions[attempt.gatewayId]) {
          await resumeConnectedOutbox(state, newSignal: false);
        } else {
          _parkUnreachableOutbox(state, error);
        }
      }
    } finally {
      final transfer = ownedMedia;
      if (transfer != null &&
          !_context.mediaAccountUnavailable &&
          !_context.accountTerminalObserved &&
          !_context.authorityTerminal &&
          !_context.authorizationRejected &&
          !_context.authorityAuthorizationRejected &&
          _verifyFailureOwnership()) {
        // This runs after auth/topology handling. Exact accepted, cancelled,
        // restored or superseded rows are rejected by the atomic repository CAS.
        final settled =
            await (_context.repository as HermesMediaTransferRepository)
                .settleAbandonedOutboundMedia(
                  outbox: attempt,
                  transfer: transfer,
                  retryAt: localRetryAt(attempt),
                  refusedFirstUpload: refusedFirstUpload,
                );
        if (uploadReadinessLost) {
          HermesOutboxTrace.current?.reason = settled
              ? 'media_upload_readiness_lost'
              : 'stale_fence';
        }
      }
    }
  }

  /// Settles claims dropped before their HTTP call started.
  ///
  /// A gateway that stops being ready while its claim commits used to leave
  /// the row `attempting` until a restart recovered it, so the message sat
  /// unsent through every later ready pass. Nothing reached the wire, so the
  /// row goes back to the queue with its original client message ID and no
  /// retry penalty. A disposed, terminal or unauthorized session leaves the
  /// row to restart recovery and the account-loss paths, as before.
  Future<void> _releaseUnsentOutboxAttempts(
    Iterable<HermesOutboxAttemptFence> attempts, {
    String reason = 'gateway_not_ready',
  }) async {
    for (final attempt in attempts) {
      final currentTrace = HermesOutboxTrace.current;
      final trace =
          currentTrace ??
          HermesOutboxTrace(attempt, _context.protocol?.protocolVersion ?? 1);
      trace.outcome = 'released';
      trace.reason = reason;
      try {
        if (_context.mediaAccountUnavailable ||
            _context.accountTerminalObserved ||
            _context.authorityTerminal ||
            _context.authorizationRejected ||
            _context.authorityAuthorizationRejected ||
            !_verifyFailureOwnership()) {
          trace.reason = 'account_or_identity_changed';
          continue;
        }
        final repository = _context.repository;
        if (repository is HermesMediaTransferRepository) {
          final mediaRepository = repository as HermesMediaTransferRepository;
          final transfer = await mediaRepository.loadOutboundMedia(
            attempt.localMessageId,
          );
          if (!_verifyFailureOwnership()) {
            trace.reason = 'identity_changed';
            continue;
          }
          if (transfer != null) {
            if (transfer.remoteStartedAt != null) {
              // An upload or an older attempt may already exist remotely. Keep
              // that evidence, but waive this locally refused dispatch's delay.
              await _finishLoggedOutboxAttempt(
                attempt,
                HermesOutboxOutcome.temporary(
                  reasonCode:
                      attempt.previousReasonCode ??
                      HermesOutboxReasonCode.interruptedAttempt,
                  retryAt: _context.now(),
                  countsAsAttempt: false,
                ),
              );
            }
            await mediaRepository.settleAbandonedOutboundMedia(
              outbox: attempt,
              transfer: transfer,
              retryAt: _context.now(),
            );
            continue;
          }
        }
        if (repository is HermesOutboxClaimRelease) {
          await (repository as HermesOutboxClaimRelease)
              .releaseUnsentOutboxAttempt(attempt);
        } else {
          await _finishLoggedOutboxAttempt(
            attempt,
            HermesOutboxOutcome.temporary(
              reasonCode: HermesOutboxReasonCode.interruptedAttempt,
              retryAt: _context.now(),
            ),
          );
        }
      } finally {
        if (currentTrace == null) trace.complete();
      }
    }
  }

  HermesOutboxOutcome _transportOutcome(
    HermesOutboxAttemptFence attempt,
    HermesRelayTransportException error,
  ) {
    final status = error.statusCode;
    final code = error.code;
    if (code == HermesRelayErrorCode.accountDeleting) {
      return const HermesOutboxOutcome.accountUnavailable(
        HermesOutboxReasonCode.accountDeleting,
      );
    }
    if (status == 404 || code == HermesRelayErrorCode.channelArchived) {
      return HermesOutboxOutcome.topologyLost(
        code == HermesRelayErrorCode.channelArchived
            ? HermesOutboxReasonCode.channelArchived
            : HermesOutboxReasonCode.channelMissing,
      );
    }
    if (code == HermesRelayErrorCode.replyTargetUnavailable) {
      return const HermesOutboxOutcome.permanent(
        HermesOutboxReasonCode.replyTargetUnavailable,
      );
    }
    if (_isRetryableSubmitError(error)) {
      final reason = switch (error.failure) {
        HermesRelayTransportFailure.timedOut => HermesOutboxReasonCode.timedOut,
        HermesRelayTransportFailure.networkUnavailable =>
          HermesOutboxReasonCode.networkUnavailable,
        HermesRelayTransportFailure.unauthenticated =>
          HermesOutboxReasonCode.networkUnavailable,
        // A relay 429 is a send limit even with an absent or unknown code;
        // the relay answered, so it is never reported as the network.
        _ when _isQuotaCode(code) || status == 429 =>
          HermesOutboxReasonCode.quota,
        // Relay overload/outage is retryable availability loss. Reserve a
        // temporary remoteRejected marker for an actual stale-profile reply.
        _ => HermesOutboxReasonCode.networkUnavailable,
      };
      final localDelay = _retryDelay(attempt);
      final serverDelay = error.retryAfter;
      final delay = serverDelay != null && serverDelay > localDelay
          ? serverDelay
          : localDelay;
      return HermesOutboxOutcome.temporary(
        reasonCode: reason,
        retryAt: _context.now().add(delay),
        countsAsAttempt:
            classifyHermesRelayFailure(error) !=
            HermesRelayFailureClass.reachability,
      );
    }
    return const HermesOutboxOutcome.permanent(
      HermesOutboxReasonCode.remoteRejected,
    );
  }

  bool _isStaleRichAdmission(HermesRelayTransportException error) =>
      error.failure == HermesRelayTransportFailure.remoteRejected &&
      error.statusCode == 409 &&
      (error.code == HermesRelayErrorCode.deviceGenerationMismatch ||
          error.code == HermesRelayErrorCode.staleCapabilityProfile);

  Future<void> _recoverStaleRichAdmission(
    HermesOutboxAttemptFence attempt,
    HermesRichAdmission admission,
  ) async {
    if (!_verifyFailureOwnership()) return;
    // Keep one refresh per retry cycle even when a network timeout intervenes.
    // The persisted previous rejection also fences the normal restart path.
    if (attempt.previousReasonCode == HermesOutboxReasonCode.remoteRejected ||
        !_staleAdmissionRetries.add(attempt.outboxId)) {
      await _finishLoggedOutboxAttempt(
        attempt,
        const HermesOutboxOutcome.permanent(
          HermesOutboxReasonCode.remoteRejected,
        ),
      );
      return;
    }
    final retained = await _finishLoggedOutboxAttempt(
      attempt,
      HermesOutboxOutcome.temporary(
        reasonCode: HermesOutboxReasonCode.remoteRejected,
        retryAt: localRetryAt(attempt),
      ),
    );
    if (!_verifyFailureOwnership()) return;
    if (!retained ||
        _context.disposed ||
        _context.mediaAccountUnavailable ||
        _context.authorityTerminal ||
        _context.authorizationRejected ||
        _context.authorityAuthorizationRejected) {
      return;
    }
    final current = _context.gateway!(admission.gatewayId);
    final profile = current?.capabilityProfile;
    // A held response can arrive after another pass fetched a new profile.
    // Only a real, ready profile tuple proves that refresh already happened;
    // topology movement alone, or a null profile, never counts as a refresh.
    if (current != null &&
        !current.retired &&
        current.recoveryReady &&
        current.optionalEnrichmentReady &&
        profile != null &&
        (current.deviceId != admission.deviceId ||
            current.deviceGeneration != admission.deviceGeneration ||
            profile.capabilityRevision != admission.capabilityRevision)) {
      return;
    }
    if (current != null && !current.retired) {
      current.optionalEnrichmentReady = false;
      current.refreshCapabilityProfile = true;
    }
    await _nudgeTopology().then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.syncHermesSessionTimedOut
              : LogEvents.syncHermesSessionDegraded,
          fields: asyncFailureFields(
            error,
            source: 'hermes_relay_outbox',
            operation: 'recover_stale_rich_admission',
            category: 'sync',
          ),
        );
        return _handlePeriodicTopologyFailure(error);
      },
    );
  }

  bool _isRetryableSubmitError(HermesRelayTransportException error) {
    if (error.failure == HermesRelayTransportFailure.timedOut ||
        error.failure == HermesRelayTransportFailure.networkUnavailable ||
        (error.failure == HermesRelayTransportFailure.unauthenticated &&
            error.statusCode == null)) {
      return true;
    }
    final status = error.statusCode;
    return status == 429 ||
        (status != null && status >= 500 && status <= 599) ||
        _isQuotaCode(error.code);
  }

  bool _isQuotaCode(HermesRelayErrorCode? code) => switch (code) {
    HermesRelayErrorCode.gatewayQuotaExceeded ||
    HermesRelayErrorCode.pendingEnrollmentQuotaExceeded ||
    HermesRelayErrorCode.channelQuotaExceeded ||
    HermesRelayErrorCode.conversationQuotaExceeded ||
    HermesRelayErrorCode.conversationIdentityQuotaExceeded ||
    HermesRelayErrorCode.inboundQueueQuotaExceeded ||
    HermesRelayErrorCode.idempotencyQuotaExceeded ||
    HermesRelayErrorCode.appEventQuotaExceeded ||
    HermesRelayErrorCode.undeliveredByteQuotaExceeded ||
    HermesRelayErrorCode.deviceRecordQuotaExceeded ||
    HermesRelayErrorCode.deviceQuotaExceeded => true,
    _ => false,
  };

  DateTime localRetryAt(HermesOutboxAttemptFence attempt) =>
      _context.now().add(_retryDelay(attempt));

  Duration _retryDelay(HermesOutboxAttemptFence attempt) {
    final index = attempt.retryCount - 1;
    return _outboxRetryDelays[index < _outboxRetryDelays.length
        ? index
        : _outboxRetryDelays.length - 1];
  }

  /// Records the relay's account write limit from a refused hosted write.
  ///
  /// Only `rate_limited` with a valid Retry-After proves it; a quota, a full
  /// mailbox or a bare 429 stays the refused item's own retry. The relay
  /// counts the media upload and send_media POSTs as account writes; the media
  /// context and status GETs use the read window, so they never count.
  void _noteHostedWriteLimit(
    HermesRelayTransportException error, {
    required bool media,
  }) {
    final retryAfter = error.retryAfter;
    if (error.statusCode != 429 ||
        error.code != HermesRelayErrorCode.rateLimited ||
        retryAfter == null ||
        (media &&
            error.requestStage != HermesRelayRequestStage.submit &&
            error.requestStage != HermesRelayRequestStage.upload)) {
      return;
    }
    _accountAuthority.observeHostedWriteLimit(retryAfter);
  }

  bool _hostedWriteWaitActive() =>
      _accountAuthority.hostedWriteWaitRemaining > Duration.zero;

  /// Holds new claims until the account write limit ends, then wakes once.
  bool _holdForHostedWriteWait() {
    final remaining = _accountAuthority.hostedWriteWaitRemaining;
    if (remaining <= Duration.zero) return false;
    _hostedWriteWaitTimer?.cancel();
    _hostedWriteWaitTimer = _timer(remaining, () {
      _hostedWriteWaitTimer = null;
      if (!_context.disposed) unawaited(requestOutboxPass());
    });
    return true;
  }

  void _scheduleOutboxWake(DateTime? target) {
    if (_context.disposed || target == null) return;
    final delay = target.difference(_context.now());
    if (delay <= Duration.zero) {
      _outboxRerun = true;
      return;
    }
    _outboxTimer = Timer(delay, () {
      _outboxTimer = null;
      if (!_context.disposed) unawaited(requestOutboxPass());
    });
  }

  DateTime? _earlierOutboxWake(DateTime? current, DateTime? candidate) {
    if (candidate == null) return current;
    return current == null || candidate.isBefore(current) ? candidate : current;
  }
}

final class _OutboxGateResult {
  const _OutboxGateResult({this.started = 0, this.nextWakeAt});

  final int started;
  final DateTime? nextWakeAt;
}

/// Captured recipient and capability tuple for an admitted rich send.
final class HermesRichAdmission {
  const HermesRichAdmission({
    required this.state,
    required this.gatewayId,
    required this.deviceId,
    required this.deviceGeneration,
    required this.capabilityRevision,
    required this.deviceLifecycleGeneration,
    required this.topologyRevision,
  });

  final GatewaySession state;
  final String gatewayId;
  final String deviceId;
  final String deviceGeneration;
  final int? capabilityRevision;
  final int deviceLifecycleGeneration;
  final int topologyRevision;
}
