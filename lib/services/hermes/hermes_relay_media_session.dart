// SPDX-License-Identifier: MIT
part of 'hermes_relay_session.dart';

final class _MediaUploadReadinessLost implements Exception {
  const _MediaUploadReadinessLost([this.receipt]);

  final HermesMediaRemoteStartReceipt? receipt;
}

extension _HermesRelayMediaSession on HermesRelaySession {
  Future<({MediaCancelPass outcome, Duration? retryAfter})>
  _runMediaCancellations() async {
    Duration? retryAfter;
    final owner = _relay;
    if (owner is! HermesRelayMediaTransportOwner) {
      return (outcome: MediaCancelPass.idle, retryAfter: retryAfter);
    }
    final transport = (owner as HermesRelayMediaTransportOwner).media;
    final repository = _repository as HermesMediaTransferRepository;
    var outcome = MediaCancelPass.idle;
    for (final gatewayId in _media.mediaCancelGateways.toList()) {
      final state = _gateways[gatewayId];
      // An unreachable gateway's reconnect owns the relay path; its debt
      // waits without spending requests.
      if (state == null ||
          !state.recoveryReady ||
          state.retired ||
          state.unreachable) {
        continue;
      }
      final request = _mediaRequest(state);
      if (request == null) continue;
      bool ownsRequest() =>
          state.recoveryReady && _ownsMediaRequest(state, request);
      try {
        _verifyIdentity();
        final context = await transport.context(request);
        _verifyIdentity();
        if (outcome == MediaCancelPass.idle) {
          outcome = MediaCancelPass.settled;
        }
        if (!ownsRequest()) continue;
        final claims = await repository.claimMediaCancellations(
          gatewayId,
          HermesMediaRemoteIdentity(
            accountGeneration: context.accountGeneration,
            gatewayGeneration: context.gatewayGeneration,
            deviceId: context.deviceId,
            deviceGeneration: context.deviceGeneration,
          ),
        );
        for (final claim in claims) {
          var cancelled = false;
          var accepted = false;
          HermesRelayMediaHttpFailure? terminalRefusal;
          try {
            if (!ownsRequest()) {
              return (outcome: outcome, retryAfter: retryAfter);
            }
            _verifyIdentity();
            _media.mediaReadLeases[claim.transfer.id]?.requestCancel();
            try {
              cancelled = await transport.cancel(
                request,
                claim.transfer.mediaActionId,
              );
            } on HermesRelayMediaHttpFailure catch (error) {
              if (error.code == HermesRelayErrorCode.accountDeleting) rethrow;
              // log-hygiene: ignore a commit conflict is reconciled with exact status below
              // DELETE is idempotent: the relay no longer holds this upload
              // (expired or already removed), so nothing is left to cancel.
              // Keeping it as debt retried it forever.
              cancelled = _mediaCancelAlreadyGone(error, phase: 'delete');
              if (error.statusCode == 422) {
                // A refused DELETE proves nothing about delivery. GET can
                // still recover an exact commit; otherwise retain the debt.
                terminalRefusal = error;
              }
              if (!cancelled &&
                  error.statusCode != 409 &&
                  error.statusCode != 422) {
                rethrow;
              }
            }
            _verifyIdentity();
            if (!cancelled) {
              final HermesRelayMediaActionStatus status;
              try {
                status = await transport.status(
                  request,
                  claim.transfer.mediaActionId,
                );
              } on HermesRelayMediaHttpFailure catch (error) {
                // log-hygiene: ignore a gone action is logged as settled; anything else stays debt
                // The 409 said the upload may have committed, but the relay
                // has since dropped the action: nothing is left to reconcile
                // or cancel, the same idempotent reading as the DELETE above.
                cancelled = _mediaCancelAlreadyGone(error, phase: 'status');
                if (error.statusCode == 422) {
                  terminalRefusal = error;
                }
                if (!cancelled && error.statusCode != 422) rethrow;
                continue;
              }
              _verifyIdentity();
              final asset = claim.transfer.asset;
              final identity = claim.transfer.identity!;
              final intent = HermesRelayMediaUploadIntent.fromJson({
                'accountGeneration': identity.accountGeneration,
                'gatewayGeneration': identity.gatewayGeneration,
                'deviceId': identity.deviceId,
                'deviceGeneration': identity.deviceGeneration,
                'channelId': _protocolDescriptor?.protocolVersion == 3
                    ? claim.outbox.rootChannelId
                    : claim.outbox.channelId,
                if (_protocolDescriptor?.protocolVersion == 3)
                  'conversationId': claim.outbox.channelId,
                'clientMessageId': claim.outbox.clientMessageId,
                'direction': 'app_to_hermes',
                'mediaKind': asset.kind.name,
                'mime': asset.mimeType,
                'filename': asset.displayName,
                'size': asset.size,
                'declaredSha256': asset.sha256,
              });
              if (!status.matchesUpload(
                gatewayId: gatewayId,
                mediaActionId: claim.transfer.mediaActionId,
                intent: intent,
              )) {
                throw const HermesRelayWireException(
                  HermesRelayWireFailure.invalidShape,
                );
              }
              if (status.state == HermesRelayMediaActionState.committed) {
                if (!status.sendIntent!.matches(
                  _mediaSendIntent(
                    claim.outbox,
                    claim.transfer,
                    status.mediaId!,
                  ),
                )) {
                  throw const HermesRelayWireException(
                    HermesRelayWireFailure.invalidShape,
                  );
                }
                await _acceptMedia(
                  claim.outbox,
                  claim.transfer,
                  status.mediaId!,
                  status.acceptedResult!,
                );
                accepted = true;
                continue;
              }
              cancelled = status.state == HermesRelayMediaActionState.cancelled;
            }
          } finally {
            if (!cancelled && !accepted) outcome = MediaCancelPass.unsettled;
            // An unknown DELETE remains durable debt. This write never clears a
            // restore/identity fence and never consumes a file receipt.
            if (_verifyFailureOwnership()) {
              final finished = await repository.finishMediaCancellation(
                claim,
                cancelled: cancelled,
              );
              if (finished && cancelled) unawaited(_nudgeOutbox());
              if (finished && terminalRefusal != null) {
                AppLogger.instance.event(
                  LogEvents.storageHermesMediaDegraded,
                  fields: {
                    'phase': LogValue.token('cancel_reconcile'),
                    'reason': LogValue.token('terminal_refusal'),
                    'statusCode': LogValue.number(terminalRefusal.statusCode!),
                    'relayReason': LogValue.token(
                      terminalRefusal.refusalReason ?? 'unknown',
                    ),
                  },
                );
              }
            }
          }
        }
        // log-hygiene: ignore session cleanup owns the lost account lifetime
      } on SyncOwnershipException {
        unawaited(_requestCleanup());
        return (outcome: MediaCancelPass.idle, retryAfter: retryAfter);
      } on Object catch (error) {
        if (!_verifyFailureOwnership()) {
          return (outcome: MediaCancelPass.idle, retryAfter: retryAfter);
        }
        final failure = error is HermesRelayMediaHttpFailure
            ? HermesRelayTransportException(
                HermesRelayTransportFailure.remoteRejected,
                statusCode: error.statusCode,
                code: error.code,
                retryAfter: error.retryAfter,
              )
            : error;
        if (_isAccountDeleting(failure)) {
          _reportMediaCancelFailure(failure, terminalAccount: true);
          await _handleAccountDeleting(failure, knownGatewayIds: [gatewayId]);
          return (outcome: MediaCancelPass.idle, retryAfter: retryAfter);
        }
        if (_handleAuthorizationRejection(failure)) {
          return (outcome: MediaCancelPass.idle, retryAfter: retryAfter);
        }
        final serverDelay = failure is HermesRelayTransportException
            ? failure.retryAfter
            : null;
        if (serverDelay != null &&
            (retryAfter == null || serverDelay > retryAfter)) {
          retryAfter = serverDelay;
        }
        state.lastFailure = HermesRelaySessionFailure.remoteWork;
        outcome = MediaCancelPass.unsettled;
        _reportMediaCancelFailure(failure);
      }
    }
    return (outcome: outcome, retryAfter: retryAfter);
  }

  /// Whether a media-action failure means the relay no longer holds the
  /// upload, which settles cancellation debt instead of retrying it.
  bool _mediaCancelAlreadyGone(
    HermesRelayMediaHttpFailure error, {
    required String phase,
  }) {
    final statusCode = error.statusCode;
    if (statusCode != 404 && statusCode != 410) return false;
    AppLogger.instance.event(
      LogEvents.storageHermesMediaCancelObserved,
      fields: {
        'reason': LogValue.token('already_gone'),
        'phase': LogValue.token(phase),
        'statusCode': LogValue.number(statusCode!),
      },
    );
    return true;
  }

  /// One warning when cancellation debt starts failing, then a bounded
  /// summary; the status and class say whether it is the network, throttling
  /// or a relay rejection such as an expired action.
  void _reportMediaCancelFailure(Object error, {bool terminalAccount = false}) {
    final decision = _media.mediaCancelStreak.recordFailure();
    if (decision == HermesFailureStreakLog.suppressed && !terminalAccount) {
      return;
    }
    final statusCode = switch (error) {
      HermesRelayMediaHttpFailure(:final statusCode) => statusCode,
      HermesRelayTransportException(:final statusCode) => statusCode,
      DioException(:final response) => response?.statusCode,
      _ => null,
    };
    AppLogger.instance.event(
      LogEvents.storageHermesMediaDegraded,
      fields: {
        ...asyncFailureFields(
          error,
          source: 'hermes_relay_media_session',
          operation: 'cancel_reconcile',
          category: 'sync',
        ),
        if (error is HermesRelayTransportException && error.code != null)
          'relayCode': LogValue.token(enumToken(error.code!.name)),
        'phase': LogValue.token('cancel_reconcile'),
        'reason': LogValue.token(
          terminalAccount
              ? 'account_terminal'
              : decision == HermesFailureStreakLog.first
              ? 'interrupted'
              : 'repeated',
        ),
        if (error is HermesRelayTransportException && error.retryAfter != null)
          'retryAfterMs': LogValue.elapsed(error.retryAfter!),
        'failureClass': LogValue.name(classifyHermesRelayFailure(error)),
        if (statusCode != null) 'statusCode': LogValue.number(statusCode),
        'failureCount': LogValue.count(_media.mediaCancelStreak.failureCount),
        if (decision == HermesFailureStreakLog.summary)
          'suppressedCount': LogValue.count(
            _media.mediaCancelStreak.takeSuppressed(),
          ),
      },
    );
  }

  Future<bool> _declineMediaReceipt({
    required String gatewayId,
    required int receiptId,
    required int transferFence,
  }) async {
    _ensureActive();
    final repository = _repository;
    if (repository is! HermesMediaTransferRepository) return false;
    final requested = await (repository as HermesMediaTransferRepository)
        .requestMediaDecline(
          gatewayId: gatewayId,
          receiptId: receiptId,
          transferFence: transferFence,
        );
    _verifyIdentity();
    if (!requested) return false;
    _media.attempts[receiptId]?.stop();
    _media.mediaReadLeases[receiptId]?.requestCancel();
    _media.mediaWriteOperations[receiptId]?.requestCancel();
    final state = _gateways[gatewayId];
    if (state != null) {
      runDetachedAction(
        event: LogEvents.storageHermesMediaDegraded,
        action: () => _nudge(state),
      );
    }
    unawaited(_nudgeOutbox());
    return true;
  }

  Future<T> _mediaRecoveryControl<T>(Future<T> Function() run) async {
    try {
      return await run();
    } on HermesRelayMediaHttpFailure catch (error) {
      throw HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: error.statusCode,
        code: error.code,
        retryAfter: error.retryAfter,
      );
    }
  }

  bool _ownsMediaRecovery(
    GatewaySession state,
    HermesGatewayRecoverySnapshot snapshot,
    HermesRelayMediaRequest request,
  ) =>
      !_accountUnavailable &&
      _recoverySnapshotIsCurrent(state, snapshot) &&
      identical(_gateways[state.gatewayId], state) &&
      state.deviceId == request.deviceId &&
      state.deviceGeneration == request.deviceGeneration &&
      identical(_protocolDescriptor, request.protocol) &&
      state.capabilityProfile?.capabilityRevision == request.capabilityRevision;

  Future<void> _verifyReceiptBytes(
    HermesMediaReadLease lease,
    HermesStoredMedia asset, {
    void Function()? verifyCurrent,
  }) async {
    verifyCurrent?.call();
    if (lease.version != asset.version ||
        lease.size != asset.size ||
        lease.sha256 != asset.sha256) {
      throw const FormatException('Media receipt file identity changed');
    }
    var size = 0;
    final digest = await crypto.sha256
        .bind(
          lease.plaintext.map((chunk) {
            verifyCurrent?.call();
            size += chunk.length;
            if (size > hermesMediaMaximumBytes) {
              throw const FormatException('Media receipt exceeds bound');
            }
            return chunk;
          }),
        )
        .single;
    verifyCurrent?.call();
    if (size != asset.size || digest.toString() != asset.sha256) {
      throw const FormatException('Media receipt integrity failed');
    }
  }

  Future<List<HermesRemoteEvent>> _prepareMediaEventPrefix(
    GatewaySession state,
    HermesGatewayRecoverySnapshot snapshot,
    HermesRelayEventsPageV2 page, {
    Set<String>? blockedChannels,
    DateTime? requestedAt,
  }) async {
    final events = page.events
        .map((e) => e.toRemoteEvent())
        .toList(growable: false);
    final blocked = blockedChannels ?? <String>{};
    Future<void> projectIndependent(List<HermesRemoteEvent> ready) =>
        blockedChannels == null
        ? Future<void>.value()
        : _recoveryRepository!
              .projectIndependentChannelEvents(
                HermesRecoveryRealPage(
                  fence: snapshot.fence,
                  requestedAfterCursor: events.first.sequence - 1,
                  nextCursor: events.last.sequence,
                  events: ready,
                ),
                blockedChannels: blocked,
              )
              .then(
                (_) => _endTypingForShown(state, ready, blocked, requestedAt),
              );
    if (!events.any((event) => event.media != null)) {
      if (blocked.isNotEmpty) await projectIndependent(events);
      return events;
    }
    // Text in independent channels becomes visible even while a file is held.
    await projectIndependent(events);
    if (!_gatewayPersistenceIsCurrent(state)) return const [];

    final owner = _relay;
    final repository = _repository;
    final vault = _mediaVault;
    final request = _mediaRequest(state);
    if (owner is! HermesRelayMediaTransportOwner ||
        repository is! HermesMediaTransferRepository ||
        vault == null ||
        request == null) {
      blocked.addAll(
        events
            .where((event) => event.media != null)
            .map((event) => event.channelId),
      );
      return events.takeWhile((e) => e.media == null).toList(growable: false);
    }
    if (!_outbox.watching) {
      // Publish the session and start its send watcher before the first file
      // can wait on I/O. Skip must be reachable during initial catch-up too.
      state.deferredStartupMedia = true;
      blocked.addAll(
        events.where((e) => e.media != null).map((e) => e.channelId),
      );
      return events.takeWhile((e) => e.media == null).toList(growable: false);
    }
    final transport = (owner as HermesRelayMediaTransportOwner).media;
    final mediaRepository = repository as HermesMediaTransferRepository;
    final profile = state.capabilityProfile;
    final context = await _mediaRecoveryControl(
      () => transport.context(request),
    );
    void verifyRecovery() {
      try {
        _verifyIdentity();
        if (!_ownsMediaRecovery(state, snapshot, request) ||
            !identical(state.capabilityProfile, profile) ||
            !context.matchesRequest(
              gatewayId: request.gatewayId,
              deviceId: request.deviceId,
              deviceGeneration: request.deviceGeneration,
              capabilityRevision: request.capabilityRevision,
            )) {
          throw const HermesMessengerException(
            HermesMessengerFailure.gatewayEpochMismatch,
          );
        }
      } catch (error) {
        // The real transport is cancelled; its caller still joins settlement.
        transport.requestStop(gatewayId: request.gatewayId);
        rethrow;
      }
    }

    verifyRecovery();
    final identity = HermesMediaRemoteIdentity(
      accountGeneration: context.accountGeneration,
      gatewayGeneration: context.gatewayGeneration,
      deviceId: context.deviceId,
      deviceGeneration: context.deviceGeneration,
    );
    bool sendIsCurrent() =>
        _ownsMediaRecovery(state, snapshot, request) &&
        identical(state.capabilityProfile, profile) &&
        snapshot.isReady;
    state.mediaSendIsCurrent = sendIsCurrent;
    for (final waiter in state.mediaSendWaiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
    unawaited(_nudgeOutbox());
    final prepared = await Future.wait(
      events.map((event) async {
        if (event.media == null) return event;
        if (!_ownsMediaRecovery(state, snapshot, request)) return null;
        verifyRecovery();
        final preparedWork = await mediaRepository.prepareMediaReceipt(
          recovery: snapshot.fence,
          identity: identity,
          event: event,
        );
        verifyRecovery();
        if (preparedWork == null ||
            !_ownsMediaRecovery(state, snapshot, request)) {
          return null;
        }
        var work = preparedWork;
        if (!work.userDeclined && _media.attempts.containsKey(work.id)) {
          // The old file owner is still settling. A replay may claim a new
          // fence, but cannot start I/O or leave that fresh claim attempting.
          await mediaRepository.finishMediaReceipt(
            work,
            failure: HermesMediaReasonCode.unavailable,
          );
          return null;
        }
        final attempt = InboundMediaAttempt();
        void verifyReceipt() {
          try {
            verifyRecovery();
            if (!attempt.active ||
                work.identity != identity ||
                work.event.eventId != event.eventId ||
                work.event.media?.mediaId != event.media!.mediaId) {
              throw const HermesMessengerException(
                HermesMessengerFailure.gatewayEpochMismatch,
              );
            }
          } catch (error) {
            _media.mediaReadLeases[work.id]?.requestCancel();
            _media.mediaWriteOperations[work.id]?.requestCancel();
            rethrow;
          }
        }

        HermesStoredMedia? verified;
        Future<void> receive() async {
          if (event.media!.responsibility ==
                  HermesMediaResponsibility.mediaRequired &&
              !work.userDeclined) {
            if (work.asset.state == HermesMediaAssetState.ready) {
              try {
                verifyReceipt();
                final lease = await vault.openVerifiedRead(work.asset.version);
                _media.mediaReadLeases[work.id] = lease;
                _media.mediaReadGateways[work.id] = state.gatewayId;
                try {
                  await _verifyReceiptBytes(
                    lease,
                    work.asset,
                    verifyCurrent: verifyReceipt,
                  );
                  verified = work.asset;
                } finally {
                  await lease.close();
                  _media.mediaReadLeases.remove(work.id);
                  _media.mediaReadGateways.remove(work.id);
                }
              } catch (error) {
                // log-hygiene: ignore file verification failures use a new fenced receive asset below; failure is otherwise persisted by the outer handler
                if (error is! FormatException &&
                    error is! HermesMediaUnavailableException &&
                    error is! FileSystemException) {
                  rethrow;
                }
                if (!_ownsMediaRecovery(state, snapshot, request)) {
                  return;
                }
                verifyReceipt();
                final replacement = await vault.replaceUnsavedReceiptAsset(
                  work,
                );
                verifyReceipt();
                if (replacement == null) rethrow;
                work = replacement;
              }
            }
            if (verified == null) {
              if (!_ownsMediaRecovery(state, snapshot, request)) return;
              late final HermesMediaWriteOperation writer;
              try {
                verifyReceipt();
                writer = await vault.beginStore(
                  event.media!.storeIntent(work.asset.version),
                );
              } on HermesMediaUnavailableException {
                verifyReceipt();
                final replacement = await vault.replaceUnsavedReceiptAsset(
                  work,
                );
                verifyReceipt();
                if (replacement == null) rethrow;
                work = replacement;
                verifyReceipt();
                writer = await vault.beginStore(
                  event.media!.storeIntent(work.asset.version),
                );
              }
              _media.mediaWriteOperations[work.id] = writer;
              _media.mediaReadGateways[work.id] = state.gatewayId;
              try {
                if (!_ownsMediaRecovery(state, snapshot, request)) {
                  return;
                }
                verifyReceipt();
                final asset = work.asset.version;
                await transport.download(
                  request.protocol.protocolVersion == 3
                      ? request.forConversation(
                          event.conversation!.address.rootChannelId,
                          event.channelId,
                        )
                      : request,
                  mediaId: event.media!.mediaId,
                  eventId: event.eventId,
                  cancelToken: attempt.cancel,
                  consume: (bytes) async {
                    verifyReceipt();
                    Stream<List<int>> ownedBytes() async* {
                      verifyReceipt();
                      await for (final chunk in bytes) {
                        verifyReceipt();
                        if (work.asset.version != asset) {
                          throw const HermesMessengerException(
                            HermesMessengerFailure.gatewayEpochMismatch,
                          );
                        }
                        yield chunk;
                      }
                      verifyReceipt();
                    }

                    verified = await writer.write(ownedBytes());
                    verifyReceipt();
                    if (verified!.version != asset) {
                      throw const HermesMessengerException(
                        HermesMessengerFailure.gatewayEpochMismatch,
                      );
                    }
                  },
                );
                verifyReceipt();
              } finally {
                await writer.close();
                _media.mediaWriteOperations.remove(work.id);
                _media.mediaReadGateways.remove(work.id);
              }
            }
          }
        }

        try {
          if (event.media!.responsibility ==
                  HermesMediaResponsibility.mediaRequired &&
              !work.userDeclined) {
            _media.attempts[work.id] = attempt;
            final receiving = _trackOwnedWork(
              _media.withMediaTransfer(receive).whenComplete(() {
                if (identical(_media.attempts[work.id], attempt)) {
                  _media.attempts.remove(work.id);
                }
              }),
            );
            // One budget includes waiting for capacity, file I/O, cipher
            // work and real cleanup. The old owner stays tracked until its
            // I/O settles; the receipt can become retryable sooner.
            await bounded(
              Future.any<void>([receiving, attempt.stopped.future]),
              within: InteractionBudgets.longOperation,
              onTimeout: LogEvents.storageHermesMediaDegraded,
              fields: {'phase': LogValue.token('inbound_attempt')},
            );
            if (!attempt.active) return null;
          }
          if (!_ownsMediaRecovery(state, snapshot, request)) return null;
          verifyReceipt();
          await mediaRepository.finishMediaReceipt(work, verified: verified);
          verifyReceipt();
          if (!_ownsMediaRecovery(state, snapshot, request)) return null;
          return event.withMediaReceipt(work);
          // log-hygiene: ignore bounded above logs the timeout; the receipt below retains its unknown outcome
        } on TimeoutException {
          // bounded reports the distinct timeout; the database fence
          // prevents the still-owned cleanup from publishing a late result.
          attempt.stop();
          _media.mediaReadLeases[work.id]?.requestCancel();
          _media.mediaWriteOperations[work.id]?.requestCancel();
          if (!_ownsMediaRecovery(state, snapshot, request)) return null;
          await mediaRepository.finishMediaReceipt(
            work,
            failure: HermesMediaReasonCode.timedOut,
          );
          return null;
        } catch (error) {
          // log-hygiene: ignore receive failures are retained with bounded retry state; auth and stale ownership propagate to existing recovery
          if (error is SyncOwnershipException ||
              error is HermesMessengerException) {
            rethrow;
          }
          if (error is HermesRelayMediaHttpFailure &&
              (error.statusCode == 401 || error.statusCode == 403)) {
            throw HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              statusCode: error.statusCode,
              code: error.code,
            );
          }
          if (!_ownsMediaRecovery(state, snapshot, request)) return null;
          await mediaRepository.finishMediaReceipt(
            work,
            failure: error is FormatException
                ? HermesMediaReasonCode.integrity
                : HermesMediaReasonCode.unavailable,
          );
          return null;
        }
      }),
    );
    for (var i = 0; i < events.length; i++) {
      if (prepared[i] == null) blocked.add(events[i].channelId);
    }
    if (_gatewayPersistenceIsCurrent(state)) {
      await projectIndependent([
        for (var i = 0; i < events.length; i++) prepared[i] ?? events[i],
      ]);
    }
    return prepared
        .takeWhile((event) => event != null)
        .cast<HermesRemoteEvent>()
        .toList(growable: false);
  }

  Future<HermesGatewayRecoverySnapshot?> _acknowledgeMediaExact(
    GatewaySession state,
    HermesGatewayRecoverySnapshot snapshot,
    int target,
    List<HermesMediaAcknowledgement> dispositions,
  ) async {
    final owner = _relay;
    final request = _mediaRequest(state);
    final vault = _mediaVault;
    if (owner is! HermesRelayMediaTransportOwner ||
        request == null ||
        vault == null) {
      return null;
    }
    final transport = (owner as HermesRelayMediaTransportOwner).media;
    final context = await _mediaRecoveryControl(
      () => transport.context(request),
    );
    if (!_ownsMediaRecovery(state, snapshot, request)) return null;
    final identity = HermesMediaRemoteIdentity(
      accountGeneration: context.accountGeneration,
      gatewayGeneration: context.gatewayGeneration,
      deviceId: context.deviceId,
      deviceGeneration: context.deviceGeneration,
    );
    if (dispositions.any((d) => d.identity != identity)) return null;
    await Future.wait(
      dispositions
          .where((d) => d.disposition == HermesMediaLocalDisposition.saved)
          .map(
            (d) => _media.withMediaTransfer(() async {
              if (!_ownsMediaRecovery(state, snapshot, request)) {
                throw const HermesMessengerException(
                  HermesMessengerFailure.gatewayEpochMismatch,
                );
              }
              final lease = await vault.openVerifiedRead(d.asset.version);
              _media.mediaReadLeases[d.id] = lease;
              _media.mediaReadGateways[d.id] = state.gatewayId;
              try {
                await _verifyReceiptBytes(
                  lease,
                  d.asset,
                  verifyCurrent: () {
                    _verifyIdentity();
                    if (!_ownsMediaRecovery(state, snapshot, request) ||
                        !context.matchesRequest(
                          gatewayId: request.gatewayId,
                          deviceId: request.deviceId,
                          deviceGeneration: request.deviceGeneration,
                          capabilityRevision: request.capabilityRevision,
                        )) {
                      lease.requestCancel();
                      throw const HermesMessengerException(
                        HermesMessengerFailure.gatewayEpochMismatch,
                      );
                    }
                  },
                );
              } finally {
                await lease.close();
                _media.mediaReadLeases.remove(d.id);
                _media.mediaReadGateways.remove(d.id);
              }
            }),
          ),
    );
    if (!_ownsMediaRecovery(state, snapshot, request)) return null;
    await _mediaRecoveryControl(
      () => transport.acknowledge(
        request,
        throughCursor: target,
        dispositions: dispositions,
      ),
    );
    if (!_ownsMediaRecovery(state, snapshot, request)) return null;
    return (_repository as HermesMediaTransferRepository)
        .confirmMediaAcknowledgement(snapshot.fence, target, dispositions);
  }

  HermesRelayMediaRequest? _mediaRequest(GatewaySession state) {
    final profile = state.capabilityProfile;
    final protocol = _protocolDescriptor;
    final generation = state.deviceGeneration;
    if (profile == null ||
        protocol == null ||
        generation == null ||
        !profile
            .effectiveCapabilities(protocol)
            .contains(HermesRelayProtocolCapability.privateMedia)) {
      return null;
    }
    return HermesRelayMediaRequest(
      gatewayId: state.gatewayId,
      deviceId: state.deviceId,
      deviceGeneration: generation,
      capabilityRevision: profile.capabilityRevision,
      protocol: protocol,
    );
  }

  bool _ownsMediaRequest(
    GatewaySession state,
    HermesRelayMediaRequest request,
  ) =>
      !_disposed &&
      !_accountUnavailable &&
      !state.retired &&
      identical(_gateways[state.gatewayId], state) &&
      state.deviceId == request.deviceId &&
      state.deviceGeneration == request.deviceGeneration &&
      state.capabilityProfile?.capabilityRevision == request.capabilityRevision;

  Future<void> _sendMediaOutbox(
    HermesOutboxAttemptFence attempt,
    GatewaySession state,
    HermesMediaTransfer original, {
    required void Function(HermesMediaTransfer transfer) onPrepared,
    required void Function(HermesRichAdmission admission) onAdmission,
    required void Function(HermesMediaRemoteStartReceipt?)
    onUploadReadinessLost,
  }) async {
    final trace = HermesOutboxTrace.current;
    trace?.mediaPhase = HermesOutboxMediaPhase.context;
    final repository = _repository as HermesMediaTransferRepository;
    final owner = _relay;
    final request = _mediaRequest(state);
    final vault = _mediaVault;
    if (owner is! HermesRelayMediaTransportOwner ||
        request == null ||
        vault == null ||
        original.restoreQuarantined) {
      await _finishLoggedOutboxAttempt(
        attempt,
        const HermesOutboxOutcome.permanent(
          HermesOutboxReasonCode.remoteRejected,
        ),
      );
      trace?.reason = switch (true) {
        _ when owner is! HermesRelayMediaTransportOwner =>
          'media_transport_unavailable',
        _ when request == null => 'media_profile_unavailable',
        _ when vault == null => 'media_vault_unavailable',
        _ => 'media_restore_quarantined',
      };
      return;
    }
    final transport = (owner as HermesRelayMediaTransportOwner).media;
    bool ownsRequest() =>
        _ownsMediaRequest(state, request) && state.outboxReady;
    // Capture the exact profile before the first remote admission check. A stale
    // context/upload/status/send must refresh topology without minting new IDs.
    final admission = HermesRichAdmission(
      state: state,
      gatewayId: attempt.gatewayId,
      deviceId: request.deviceId,
      deviceGeneration: request.deviceGeneration,
      capabilityRevision: request.capabilityRevision,
      deviceLifecycleGeneration: state.deviceLifecycleGeneration,
      topologyRevision: state.topologyRevision,
    );
    onAdmission(admission);
    // Only the send is a submit and only the upload POST an upload; context and
    // status reads stay unknown, so a refused write is told from a refused read.
    var requestStage = HermesRelayRequestStage.unknown;
    try {
      trace?.reason = 'media_context_owner_changed';
      final context = await transport.context(request);
      _verifyIdentity();
      if (!ownsRequest()) return;
      trace?.reason = 'media_prepare_owner_changed';
      final transfer = await repository.prepareOutboundMedia(
        outbox: attempt,
        identity: HermesMediaRemoteIdentity(
          accountGeneration: context.accountGeneration,
          gatewayGeneration: context.gatewayGeneration,
          deviceId: context.deviceId,
          deviceGeneration: context.deviceGeneration,
        ),
      );
      if (transfer == null) return;
      onPrepared(transfer);
      _verifyIdentity();
      if (!ownsRequest()) return;
      var remoteStarted = transfer.remoteStartedAt != null;
      bool ownsDispatch() {
        final ownsProfile = _ownsMediaRequest(state, request);
        final ready = ownsProfile && state.outboxReady;
        if (ownsProfile && !ready && !remoteStarted) {
          throw const _MediaUploadReadinessLost();
        }
        return ready;
      }

      Future<void> beforeDispatch({bool upload = false}) async {
        _verifyIdentity();
        HermesMediaRemoteStartReceipt? receipt;
        if (!ownsDispatch() ||
            !await repository.beginMediaRemoteAction(
              attempt,
              transfer,
              onFirstWrite: upload && !remoteStarted
                  ? (value) => receipt = value
                  : null,
            )) {
          throw StateError('Media dispatch lost its owner');
        }
        remoteStarted = true;
        _verifyIdentity();
        final ownsProfile = _ownsMediaRequest(state, request);
        if (!ownsProfile || !state.outboxReady) {
          if (receipt != null &&
              ownsProfile &&
              _gatewayPersistenceIsCurrent(state) &&
              state.deviceLifecycleGeneration ==
                  admission.deviceLifecycleGeneration &&
              state.topologyRevision == admission.topologyRevision) {
            throw _MediaUploadReadinessLost(receipt);
          }
          throw StateError('Media dispatch profile changed');
        }
      }

      trace?.reason = 'media_upload_owner_changed';
      final asset = transfer.asset;
      final intent = HermesRelayMediaUploadIntent.fromJson({
        'accountGeneration': context.accountGeneration,
        'gatewayGeneration': context.gatewayGeneration,
        'deviceId': context.deviceId,
        'deviceGeneration': context.deviceGeneration,
        'channelId': _protocolDescriptor?.protocolVersion == 3
            ? attempt.rootChannelId
            : attempt.channelId,
        if (_protocolDescriptor?.protocolVersion == 3)
          'conversationId': attempt.channelId,
        'clientMessageId': attempt.clientMessageId,
        'direction': 'app_to_hermes',
        'mediaKind': asset.kind.name,
        'mime': asset.mimeType,
        'filename': asset.displayName,
        'size': asset.size,
        'declaredSha256': asset.sha256,
      });
      HermesRelayMediaActionStatus? status;
      if (transfer.remoteStartedAt != null) {
        trace?.mediaPhase = HermesOutboxMediaPhase.verify;
        await _media.withMediaTransfer(() async {
          final lease = await vault.openVerifiedRead(asset.version);
          _media.mediaReadLeases[transfer.id] = lease;
          _media.mediaReadGateways[transfer.id] = attempt.gatewayId;
          try {
            final digest = await crypto.sha256.bind(lease.plaintext).single;
            if (digest.toString() != intent.sha256) {
              throw const HermesRelayWireException(
                HermesRelayWireFailure.invalidShape,
              );
            }
          } finally {
            await lease.close();
            _media.mediaReadLeases.remove(transfer.id);
            _media.mediaReadGateways.remove(transfer.id);
          }
        });
        _verifyIdentity();
        if (!ownsRequest()) return;
        trace?.mediaPhase = HermesOutboxMediaPhase.status;
        try {
          status = await transport.status(request, transfer.mediaActionId);
        } on HermesRelayMediaHttpFailure catch (error) {
          // log-hygiene: ignore only a validated status absence permits original-ID replay; other HTTP outcomes reach the outbox handler
          if (error.statusCode != 404) rethrow;
        }
        _verifyIdentity();
        if (!ownsRequest()) return;
      }
      if (status == null ||
          status.state == HermesRelayMediaActionState.retryable) {
        if (status != null &&
            !status.matchesUpload(
              gatewayId: attempt.gatewayId,
              mediaActionId: transfer.mediaActionId,
              intent: intent,
            )) {
          throw const HermesRelayWireException(
            HermesRelayWireFailure.invalidShape,
          );
        }
        trace?.mediaPhase = HermesOutboxMediaPhase.upload;
        status = await _media.withMediaTransfer(() async {
          final current = await repository.loadOutboundMedia(
            attempt.localMessageId,
          );
          _verifyIdentity();
          if (current == null ||
              current.fence != transfer.fence ||
              current.cancelState != HermesMediaCancelState.none ||
              current.restoreQuarantined ||
              !ownsDispatch()) {
            throw StateError('Media upload lost its fence');
          }
          final lease = await vault.openVerifiedRead(asset.version);
          _media.mediaReadLeases[transfer.id] = lease;
          _media.mediaReadGateways[transfer.id] = attempt.gatewayId;
          try {
            _verifyIdentity();
            if (!ownsDispatch()) {
              throw StateError('Media profile changed');
            }
            requestStage = HermesRelayRequestStage.upload;
            return await transport.upload(
              request,
              actionId: transfer.mediaActionId,
              intent: intent,
              source: lease,
              beforeDispatch: () => beforeDispatch(upload: true),
            );
          } finally {
            await lease.close();
            _media.mediaReadLeases.remove(transfer.id);
            _media.mediaReadGateways.remove(transfer.id);
          }
        });
      }
      _identityGuard.requireOwnedAuthenticatedPartition();
      if (status == null) throw StateError('Media status is absent');
      if (!status.matchesUpload(
        gatewayId: attempt.gatewayId,
        mediaActionId: transfer.mediaActionId,
        intent: intent,
      )) {
        throw const HermesRelayWireException(
          HermesRelayWireFailure.invalidShape,
        );
      }
      if (status.state == HermesRelayMediaActionState.committed) {
        final send = _mediaSendIntent(attempt, transfer, status.mediaId!);
        if (!status.sendIntent!.matches(send)) {
          throw const HermesRelayWireException(
            HermesRelayWireFailure.invalidShape,
          );
        }
        await _acceptMedia(
          attempt,
          transfer,
          status.mediaId!,
          status.acceptedResult!,
        );
        return;
      }
      if (!ownsRequest()) return;
      if (status.state != HermesRelayMediaActionState.ready) {
        if (trace != null &&
            trace.mediaPhase == HermesOutboxMediaPhase.status) {
          trace.mediaStatus = status.state;
        }
        await repository.finishOutboundMedia(
          outbox: attempt,
          transfer: transfer,
          state: HermesMediaTransferState.outcomeUnknown,
          relayMediaId: status.mediaId,
          reason: HermesMediaReasonCode.interrupted,
        );
        await _finishLoggedOutboxAttempt(
          attempt,
          HermesOutboxOutcome.temporary(
            reasonCode: HermesOutboxReasonCode.networkUnavailable,
            retryAt: _localRetryAt(attempt),
          ),
        );
        return;
      }
      trace?.mediaPhase = HermesOutboxMediaPhase.submit;
      final ready = await repository.finishOutboundMedia(
        outbox: attempt,
        transfer: transfer,
        state: HermesMediaTransferState.ready,
        relayMediaId: status.mediaId,
      );
      _verifyIdentity();
      if (!ready || !ownsRequest()) return;
      // Re-read after every await before send. No ready upload bypasses cancel.
      final current = await repository.loadOutboundMedia(
        attempt.localMessageId,
      );
      _verifyIdentity();
      if (!ownsRequest() ||
          current == null ||
          current.fence != transfer.fence ||
          current.cancelState != HermesMediaCancelState.none ||
          current.restoreQuarantined) {
        return;
      }
      trace?.reason = 'media_send_owner_changed';
      requestStage = HermesRelayRequestStage.submit;
      final accepted = await transport.send(
        request,
        _mediaSendIntent(attempt, transfer, status.mediaId!),
        beforeDispatch: beforeDispatch,
      );
      _identityGuard.requireOwnedAuthenticatedPartition();
      await _acceptMedia(attempt, transfer, status.mediaId!, accepted);
      // log-hygiene: ignore the outbox emits this reason after fenced settlement
    } on _MediaUploadReadinessLost catch (lost) {
      onUploadReadinessLost(lost.receipt);
    } on HermesRelayMediaHttpFailure catch (error) {
      // log-hygiene: ignore the existing outbox handler persists bounded HTTP status and handles auth loss
      throw HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: error.statusCode,
        code: error.code,
        retryAfter: error.retryAfter,
        requestStage: requestStage,
      );
    }
  }

  HermesRelayMediaSendIntent _mediaSendIntent(
    HermesOutboxAttemptFence attempt,
    HermesMediaTransfer transfer,
    String mediaId,
  ) => HermesRelayMediaSendIntent.fromJson({
    'type': 'send_media',
    'channelId': _protocolDescriptor?.protocolVersion == 3
        ? attempt.rootChannelId
        : attempt.channelId,
    if (_protocolDescriptor?.protocolVersion == 3)
      'conversationId': attempt.channelId,
    'clientMessageId': attempt.clientMessageId,
    'mediaActionId': transfer.mediaActionId,
    'mediaId': mediaId,
    'mediaKind': transfer.asset.kind.name,
    'caption': attempt.text,
    if (attempt.replyToRelayMessageId != null)
      'replyToMessageId': attempt.replyToRelayMessageId,
  });

  Future<void> _acceptMedia(
    HermesOutboxAttemptFence attempt,
    HermesMediaTransfer transfer,
    String mediaId,
    HermesRelayMessageAccepted accepted,
  ) async {
    if (_authorizationRejected || _accountAuthority.authorizationRejected) {
      return;
    }
    _identityGuard.requireOwnedAuthenticatedPartition();
    if (accepted.gatewayId != attempt.gatewayId ||
        accepted.channelId !=
            (_protocolDescriptor?.protocolVersion == 3
                ? attempt.rootChannelId
                : attempt.channelId) ||
        accepted.conversationId !=
            (_protocolDescriptor?.protocolVersion == 3
                ? attempt.channelId
                : null) ||
        accepted.messageId != attempt.clientMessageId) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    }
    final applied = await (_repository as HermesMediaTransferRepository)
        .finishOutboundMedia(
          outbox: attempt,
          transfer: transfer,
          state: HermesMediaTransferState.ready,
          relayMediaId: mediaId,
          acceptance: HermesOutboxAcceptance(
            relayMessageId: accepted.messageId,
            eventId: accepted.eventId,
            sequence: accepted.sequence,
          ),
        );
    HermesOutboxTrace.current?.record(
      HermesOutboxOutcome.accepted(
        HermesOutboxAcceptance(
          relayMessageId: accepted.messageId,
          eventId: accepted.eventId,
          sequence: accepted.sequence,
        ),
      ),
      applied,
    );
  }
}
