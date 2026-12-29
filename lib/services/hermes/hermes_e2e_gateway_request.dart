// SPDX-License-Identifier: MIT
part of 'hermes_e2e_gateway.dart';

/// Request/reply ownership shares the gateway's single reader and retirement.
extension _HermesE2eRequests on HermesE2eGateway {
  Future<Map<String, dynamic>> _request(
    String operation,
    Map<String, dynamic> body, {
    String? requestId,
    Map<String, Object?>? resultOwner,
  }) async {
    final mediaOwner =
        Zone.current[HermesE2eGateway._mediaResultOwner]
            as Map<String, Object?>?;
    final owner =
        resultOwner ??
        (const {'media_intent', 'media_status'}.contains(operation) ||
                operation == 'actions' && body['type'] == 'send_media'
            ? mediaOwner
            : null);
    _checkCurrent();
    if (!_closed &&
        const {'membership_prepare', 'key_proposal'}.contains(operation)) {
      // These replies are already authenticated and applied. They read no
      // socket and must not wait behind unrelated fetch/erase work. Current
      // ownership/head and exact parameters are still checked on every reuse.
      final watch = Stopwatch()..start();
      final cached = operation == 'membership_prepare'
          ? await _preparedAddCodePlan(body)
          : await _acceptedAddCodeProposal(body);
      _checkCurrent();
      if (!_closed && cached != null) {
        addCodeEvent(
          AddCodeOperation.reconcile,
          operation == 'membership_prepare'
              ? 'prepared_plan_reused'
              : 'accepted_proposal_reused',
        );
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'stage': LogValue.token('request'),
            'state': LogValue.token('cached'),
            'operation': LogValue.token(operation),
            'durationMs': LogValue.elapsed(watch.elapsed),
          },
        );
        if (operation == 'key_proposal') {
          await _prioritizeMembershipContinuation(cached);
        }
        return cached;
      }
    }
    final verified = Completer<Map<String, dynamic>>();
    final work = _serial(() async {
      String? sharedProposalId;
      if (operation == 'key_proposal' && requestId == null) {
        final state = await transport.protocol.store.readSnapshot();
        final staged =
            state['normalProposalRequest'] ??
            await _autoProposalRequest(state, body);
        if (staged?['plan'] == body['plan_id'] &&
            staged?['proposalHash'] ==
                hex(await sha256(canonical(body['proposal']))) &&
            state['pendingRequests']?[staged['id']] != null) {
          sharedProposalId = staged['id'] as String;
          addCodeEvent(AddCodeOperation.reconcile, 'proposal_request_reused');
        }
      }
      final id = requestId ?? sharedProposalId ?? hex(randomBytes(16));
      final history = operation == 'history_import_v1';
      final credentials = operation == 'agent_credentials_v1';
      if (credentials) requireAgentCredentialsAdmission();
      if (credentials) _activeCredentialRequests.add(id);
      if (history) _activeHistoryRequests.add(id);
      _requestId = id;
      final watch = Stopwatch()..start();
      final budget =
          credentials &&
              !const {'status', 'providers'}.contains(body['command'])
          ? InteractionBudgets.hermesCredentialsMutation
          : InteractionBudgets.hermesRead;
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('request'),
          'state': LogValue.token('started'),
          'operation': LogValue.token(operation),
          'requestId': LogValue.ref(LogRef.opaque(id)),
          'budgetMs': LogValue.elapsed(budget),
        },
      );
      try {
        // Drain existing relay pages before allocating a new application request.
        // Each poll still yields to ownership checks and persists its erase.
        await _catchUp();
        if (sharedProposalId != null) {
          final staged = await transport.protocol.store.readSnapshot();
          if (!(staged['outbox'] as List).any(
            (row) => row['requestId'] == sharedProposalId,
          )) {
            // Delivery can compact the staged wire before its exact echo is
            // consumed. Reconcile once before resealing; an absent reply still
            // follows the original immutable request-ID replay path below.
            addCodeEvent(
              AddCodeOperation.reconcile,
              'proposal_reply_reconcile',
            );
            await _poll();
          }
        }
        if (operation == 'membership_prepare' && body['pair_id'] != null) {
          final plan = await _preparedAddCodePlan(body);
          if (plan != null) {
            addCodeEvent(AddCodeOperation.reconcile, 'prepared_plan_reused');
            AppLogger.instance.event(
              LogEvents.apiHermesPathObserved,
              fields: {
                'stage': LogValue.token('request'),
                'state': LogValue.token('ok'),
                'requestId': LogValue.ref(LogRef.opaque(id)),
                'durationMs': LogValue.elapsed(watch.elapsed),
                'budgetMs': LogValue.elapsed(budget),
              },
            );
            return plan;
          }
        }
        if (operation == 'key_proposal') {
          final plan = await _acceptedAddCodeProposal(body);
          if (plan != null) {
            addCodeEvent(
              AddCodeOperation.reconcile,
              'accepted_proposal_reused',
            );
            AppLogger.instance.event(
              LogEvents.apiHermesPathObserved,
              fields: {
                'stage': LogValue.token('request'),
                'state': LogValue.token('ok'),
                'requestId': LogValue.ref(LogRef.opaque(id)),
                'durationMs': LogValue.elapsed(watch.elapsed),
                'budgetMs': LogValue.elapsed(budget),
              },
            );
            return plan;
          }
        }
        if (operation == 'membership_cancel') {
          await rememberMembershipCancellation(
            transport.protocol.store,
            id,
            body,
          );
        }
        final beforeQueue = await transport.protocol.store.readSnapshot();
        if (beforeQueue['pendingRequests']?[id]?['mailboxConflict'] == true) {
          // The relay refused this request's only valid seal. Resealing the
          // same, possibly delivered action would be a different envelope.
          throw HermesE2eRequestConflict(mailbox: true, retained: true);
        }
        final epoch = beforeQueue['list']['body']['epoch'];
        final accepted = beforeQueue['r7AcceptedIdentity'];
        final own = (beforeQueue['list']['body']['devices'] as List).where(
          (d) => d['id'] == transport.protocol.endpoint,
        );
        final retainDecoder =
            accepted is Map &&
            own.length == 1 &&
            accepted['endpoint'] == transport.protocol.endpoint &&
            accepted['sign_key'] == own.single['sign_key'];
        try {
          await transport.enqueue(
            operation,
            operation == 'protocol'
                ? withAddCodeCapability(
                    {
                      ...body,
                      'accept': {
                        ...body['accept'] as List,
                        deviceProfilesCapability,
                        'membership_leave_v1',
                        'trusted_add_code_owner_pass_v1',
                      }.toList(),
                    },
                    includeAddAuto:
                        transport.protocol.addAutoEnabled || retainDecoder,
                  )
                : body,
            requestId: id,
            resultOwner: owner,
          );
        } on FormatException catch (error) {
          // A retained request ID with different content fails before publish.
          // Do not label this local refusal as a connector response.
          if (error.message != 'idempotency_conflict') rethrow;
          throw HermesE2eRequestConflict();
        }
        if (operation == 'protocol') await _drainAutoNotices();
        // The durable request is ready to send. Publishing after the first
        // response poll adds an empty fetch/erase exchange to every operation,
        // and serializes independent survivor proposals under request latency.
        await transport.flush();
        final result = await _waitRequest(
          id,
          operation,
          budget,
          (successOnly) async {
            _checkCurrent();
            final state = await transport.protocol.store.readSnapshot();
            if (state['list']['body']['epoch'] != epoch) {
              protocolFail('stale_epoch');
            }
            final results = (await transport.pending())
                .where(
                  (p) =>
                      p['request_id'] == id &&
                      _responses.contains(p['operation']),
                )
                .toList();
            if (results.isEmpty) {
              if (operation == 'key_proposal') {
                final plan = await _acceptedAddCodeProposal(body);
                if (plan != null) {
                  addCodeEvent(
                    AddCodeOperation.reconcile,
                    'accepted_proposal_reused',
                  );
                  return plan;
                }
              }
              return null;
            }
            final p = results.first;
            // A late result and its receipted replay can share a batch. Both must
            // describe the same operation; neither can replace another request.
            if (results.any((r) => canonicalString(r) != canonicalString(p))) {
              protocolFail('idempotency_conflict');
            }
            // Known refusals settle through the normal reporting boundary after
            // cleanup; probing a success must not retire a healthy reader.
            if (successOnly && p['operation'] == 'error') return null;
            var committed = false;
            if (owner != null) {
              final HermesE2eReplyDisposition disposition;
              try {
                final saved = _durableReplyOwner(state, id);
                if (saved == null) protocolFail('forbidden');
                disposition = await _settleDurableReply(state, saved, p);
              } on Object catch (error) {
                // Retain the verified reply and let the runtime report the
                // original failure without converting it into a new attempt.
                throw HermesE2eDurableReplyFailure(error);
              }
              if (disposition == HermesE2eReplyDisposition.mismatch) {
                protocolFail('forbidden');
              }
              committed = disposition == HermesE2eReplyDisposition.committed;
            } else {
              for (final result in results) {
                await transport.applied(result);
              }
            }
            if (p['operation'] == 'error') {
              if (credentials) {
                throw AgentCredentialsException.remote(p['body']['code']);
              }
              final waitMs = p['body']['retry_after_ms'];
              final wait =
                  operation == 'media_status' &&
                      p['body']['code'] == 'media_incomplete' &&
                      waitMs is int
                  ? boundHermesRelayTransportRetryAfter(
                      Duration(milliseconds: waitMs),
                    )
                  : null;
              if (wait != null) {
                // The connector's relay download was rate limited. Wait as for
                // a refused piece: keep the reader and the confirmed pieces.
                final limited = HermesBlobRateLimited(retryAfter: wait);
                AppLogger.instance.event(
                  LogEvents.apiHermesConnectDegraded,
                  fields: {
                    'stage': LogValue.token('request_reply'),
                    'gateway': LogValue.ref(
                      LogRef.gateway(transport.protocol.store.binding),
                    ),
                    'errorRuntimeType': LogValue.errorType(limited),
                    'errorCode': LogValue.errorCode(limited.errorCode),
                    'reason': LogValue.token(e2eFailureReason(limited)),
                    'connectorCode': LogValue.token('media_incomplete'),
                    'operation': LogValue.token(operation),
                    'retryAfterMs': LogValue.elapsed(wait),
                  },
                );
                throw limited;
              }
              throw HermesE2eRemoteRefusal(
                p['body']['code'],
                operation: operation,
                requestId: id,
                durablySettled: committed,
              );
            }
            if (p['operation'] != _resultFor[operation]) {
              protocolFail('invalid_shape');
            }
            return protocolMap(p['body']);
          },
          (reply) {
            if (!transport.protocol.addAutoEnabled ||
                !const {
                  'protocol',
                  'membership_prepare',
                  'key_proposal',
                  'trusted_add_auto_approve',
                }.contains(operation)) {
              return;
            }
            if (operation == 'protocol') {
              membershipLeaveSupported = (reply['capabilities'] as List)
                  .contains('membership_leave_v1');
            }
            AppLogger.instance.event(
              LogEvents.apiHermesPathObserved,
              fields: {
                'stage': LogValue.token('request'),
                'state': LogValue.token('verified'),
                'operation': LogValue.token(operation),
                'requestId': LogValue.ref(LogRef.opaque(id)),
                'durationMs': LogValue.elapsed(watch.elapsed),
              },
            );
            if (!verified.isCompleted) verified.complete(reply);
          },
        );
        await transport.protocol.store.recordRequestedEpochReconciliation(
          operation,
          body,
          result,
          epoch as int,
        );
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'stage': LogValue.token('request'),
            'state': LogValue.token('ok'),
            'requestId': LogValue.ref(LogRef.opaque(id)),
            'durationMs': LogValue.elapsed(watch.elapsed),
            'budgetMs': LogValue.elapsed(budget),
          },
        );
        if (operation == 'protocol') {
          membershipLeaveSupported = (result['capabilities'] as List).contains(
            'membership_leave_v1',
          );
          AppLogger.instance.event(
            LogEvents.apiHermesPathObserved,
            fields: {
              'stage': LogValue.token('membership_leave'),
              'supported': LogValue.flag(membershipLeaveSupported),
            },
          );
        }
        return result;
      } finally {
        _requestId = null;
        if (history) _activeHistoryRequests.remove(id);
        if (credentials) _activeCredentialRequests.remove(id);
      }
    });
    // Foreground computation may overlap relay copy cleanup. The serial work
    // still owns and joins every raw exchange before another reader can run;
    // _serial diagnoses cleanup errors even after a verified reply was exposed.
    unawaited(
      work.then<void>(
        (result) {
          if (!verified.isCompleted) verified.complete(result);
        },
        // log-hygiene: ignore _serial reports the typed failure and stable code, including cleanup after a verified result.
        onError: (Object error, StackTrace stack) {
          if (!verified.isCompleted) verified.completeError(error, stack);
        },
      ),
    );
    final reply = await verified.future;
    if (operation == 'key_proposal') {
      await _prioritizeMembershipContinuation(reply);
    }
    return reply;
  }

  Map<String, dynamic>? _durableReplyOwner(
    Map<String, dynamic> state,
    String? requestId,
  ) {
    if (commitDurableReply == null || requestId == null) return null;
    final entry = state['durableResultOwners']?[requestId];
    final pending = state['pendingRequests']?[requestId];
    if (entry is! Map ||
        pending == null ||
        entry['epoch'] != state['list']['body']['epoch'] ||
        pending['epoch'] != entry['epoch'] ||
        pending['requestHash'] != entry['hash']) {
      return null;
    }
    return protocolMap(entry);
  }

  Future<HermesE2eReplyDisposition> _settleDurableReply(
    Map<String, dynamic> state,
    Map<String, dynamic> owner,
    Map<String, dynamic> reply,
  ) async {
    final operation = owner['operation'] as String;
    final disposition =
        reply['operation'] == 'error' ||
            reply['operation'] == _resultFor[operation]
        ? await commitDurableReply!(state, owner, reply)
        : HermesE2eReplyDisposition.mismatch;
    _checkCurrent();
    if (disposition != HermesE2eReplyDisposition.mismatch) {
      await transport.applied(reply);
    } else {
      await transport.discardMismatchedReply(reply);
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('request_reply'),
          'operation': LogValue.token(operation),
          'requestId': LogValue.ref(
            LogRef.opaque(reply['request_id'] as String),
          ),
          'state': LogValue.token('dropped'),
          'reason': LogValue.token('unmatched_owner'),
        },
      );
    }
    return disposition;
  }

  void _logLateReply(
    Map<String, dynamic> owner,
    String requestId, {
    required bool replayed,
  }) {
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'stage': LogValue.token('request_reply'),
        'operation': LogValue.token(owner['operation'] as String),
        'requestId': LogValue.ref(LogRef.opaque(requestId)),
        'state': LogValue.token(replayed ? 'replayed' : 'dropped'),
        'reason': LogValue.token(
          replayed ? 'already_settled' : 'obsolete_owner',
        ),
      },
    );
  }

  Future<Map<String, dynamic>> _waitRequest(
    String id,
    String operation,
    Duration budget,
    Future<Map<String, dynamic>?> Function(bool successOnly) result,
    void Function(Map<String, dynamic>) publish,
  ) async {
    var waiting = true;
    final stop = Completer<void>();
    final work = () async {
      while (waiting) {
        // Retain a wake that crosses the fetch/apply awaits as well as one
        // arriving during the fallback. The serial request remains the reader.
        final notice = _codeFrameWake.future;
        Map<String, dynamic>? reply;
        await _poll(
          afterApply: () async {
            if (!waiting) return;
            reply = await result(true);
            if (waiting && reply != null) publish(reply!);
          },
        );
        if (!waiting) return null;
        reply ??= await result(false);
        if (!waiting) return null;
        if (reply != null) return reply;
        await Future.any([
          Future<void>.delayed(const Duration(milliseconds: 250)),
          stop.future,
          notice,
        ]);
      }
      return null;
    }();
    try {
      return (await bounded<Map<String, dynamic>?>(
        work,
        within: budget,
        onTimeout: LogEvents.apiHermesConnectTimedOut,
        fields: {
          'stage': LogValue.token('request_wait'),
          'requestId': LogValue.ref(LogRef.opaque(id)),
          'budgetMs': LogValue.elapsed(budget),
          'operation': LogValue.token(operation),
        },
      ))!;
    } on TimeoutException {
      waiting = false;
      if (_requestId == id) _requestId = null;
      if (!stop.isCompleted) stop.complete();
      _expiredRequests.add(id);
      if (_expiredRequests.length > 128) {
        _expiredRequests.remove(_expiredRequests.first);
      }
      // bounded() does not cancel work. Keep serial ownership until the current
      // raw exchange finishes (or its own bounded frame wait closes the socket).
      try {
        await work;
        AppLogger.instance.event(
          LogEvents.apiHermesPathObserved,
          fields: {
            'stage': LogValue.token('request_timeout_join'),
            'state': LogValue.token('stopped'),
            'requestId': LogValue.ref(LogRef.opaque(id)),
          },
        );
      } on Object catch (error) {
        AppLogger.instance.event(
          LogEvents.apiHermesConnectDegraded,
          fields: {
            'stage': LogValue.token('request_timeout_join'),
            'gateway': LogValue.ref(
              LogRef.gateway(transport.protocol.store.binding),
            ),
            'requestId': LogValue.ref(LogRef.opaque(id)),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.asyncReadFailed,
            ),
            if (error is LoggableError) ...error.fields,
            'reason': LogValue.token(e2eFailureReason(error)),
          },
        );
      }
      if (_closed) rethrow;
      throw HermesE2eRequestTimeout._(this);
    } finally {
      waiting = false;
      if (!stop.isCompleted) stop.complete();
    }
  }
}
