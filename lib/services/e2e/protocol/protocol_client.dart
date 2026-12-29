// SPDX-License-Identifier: MIT
import 'package:cryptography/cryptography.dart';

import '../../../core/errors/exceptions.dart';
import '../trusted_add_auto_diagnostics.dart';
import '../trusted_add_auto_event.dart';
import '../trusted_add_auto_relay.dart';
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'protocol.dart';

/// Durable foreground admission. Network Stored replies never move these pins.
final class ProtocolClient {
  ProtocolClient({
    required this.store,
    required this.endpoint,
    required this.recipientKey,
    required this.sign,
    required this.validatePayload,
    this.keys,
    this.ciphertextOnlyOperations = const {},
    this.addAutoEnabled = trustedAddAutoEnabled,
  }) {
    addAutoConfiguration(addAutoEnabled);
  }
  final SecureProtocolStore store;
  final bool addAutoEnabled;

  /// Display-only replies retain replay evidence and ciphertext, never a
  /// decoded profile cache. They can be opened again while their epoch is live.
  final Set<String> ciphertextOnlyOperations;

  Future<Map<String, dynamic>> inboxPayload(
    Map<String, dynamic> row,
    Map<String, dynamic> list,
  ) async {
    if (row['ciphertextOnly'] != true) return protocolMap(row['payload']);
    final envelope = protocolMap(row['envelope']);
    final payload = protocolMap(
      await openEnvelope(envelope, endpoint, await _recipient(list), list),
    );
    validatePayload(payload, envelope['header']['sender'] as String);
    return payload;
  }

  final BindingKeys? keys;
  String? _activatedList;
  // Public receipt indexes only. Each use compares the complete durable
  // snapshot, so aborted admissions never grant replay authority from memory.
  final _replay = <String, ReplayState>{};

  Future<void> _activate(Map<String, dynamic> list, String owner) async {
    final authority = keys;
    if (authority == null) return;
    final encoded = canonicalString(list);
    if (_activatedList == encoded) return;
    await authority.activate(list, owner);
    // Only public list evidence is retained. Sign/agreement still read OS
    // authority; a cached activation cannot authorize crypto after invalidation.
    _activatedList = encoded;
  }

  final String endpoint;
  final HpkeRecipient recipientKey;
  final Future<Signature> Function(List<int>) sign;

  /// The existing v3 integration must check negotiated operation/route/content.
  final void Function(Map<String, dynamic> payload, String sender)
  validatePayload;

  Future<void> installList(Map<String, dynamic> list, String owner) =>
      store.transaction((state) async {
        if (list['body']['binding'] != store.binding) {
          protocolFail('invalid_shape');
        }
        final previousHash = state['listHash'];
        await pinDeviceList(state, list, state['owner'] as String? ?? owner);
        final history = state['r7VerifiedLists'] as List?;
        if (history != null &&
            history.isNotEmpty &&
            hex(await sha256(canonical(history.last))) == previousHash &&
            list['body']['epoch'] == history.length + 1) {
          history.add(parseCanonical(canonical(list)));
        }
      });

  /// Ordinary ListFetch restores historical evidence only through the current
  /// pinned head. Event catch-up never installs membership or changes keys.
  Future<void> saveListHistory(List<Map<String, dynamic>> chain) =>
      store.transaction((state) async {
        if (chain.isEmpty || chain.length > 1024) {
          protocolFail('scope_mismatch');
        }
        Map<String, dynamic>? previous;
        for (final list in chain) {
          if (list['body']['binding'] != store.binding) {
            protocolFail('scope_mismatch');
          }
          await verifyDeviceList(list, state['owner'] as String, previous);
          previous = list;
        }
        if (hex(await sha256(canonical(chain.last))) != state['listHash']) {
          protocolFail('scope_mismatch');
        }
        state['r7VerifiedLists'] = [
          for (final list in chain) parseCanonical(canonical(list)),
        ];
      });

  /// Shared exact-candidate check for live envelopes and durable scope evidence.
  Future<bool> _confirmMembership(Map<String, dynamic> state) async {
    final change = state['deviceChange'];
    if (change?['candidate'] == null ||
        hex(await sha256(canonical(change['candidate']))) !=
            state['listHash']) {
      return false;
    }
    state['membershipConfirmed'] = state['listHash'];
    if (state['normalProposal'] == change['planId']) {
      state.remove('normalProposal');
    }
    state.remove('deviceChange');
    return true;
  }

  /// Pin rotation erases appScope. Its durable replacement therefore witnesses
  /// an authenticated connector scope under this exact epoch, including one
  /// admitted by an older app before it hit the bootstrap revoke fence.
  Future<void> reconcileMembershipFromScope() async {
    final confirmed = await store.transaction(
      (state) async =>
          state['appScope'] != null && await _confirmMembership(state),
    );
    if (confirmed) {
      trustedAddEvent('membership_reconciled', binding: store.binding);
    }
  }

  /// Returns new content once. A crash after commit leaves it in the inbox.
  Future<Map<String, dynamic>?> receive(List<int> wire) => _receive(wire);

  /// Admit one bounded mailbox page atomically, in authenticated stream order.
  /// No application effect or receipt escapes before the protected commit.
  /// Interruption therefore leaves either the old prefix or the complete page.
  Future<List<Map<String, dynamic>?>> receiveBatch(
    List<List<int>> wires,
  ) async {
    if (wires.length > 32) throw ArgumentError('wires');
    if (wires.isEmpty) return const [];
    final automaticEvents = <AddAutoTrace>[];
    try {
      var reconciled = false;
      final results = await store.transaction((state) async {
        final before = state['membershipConfirmed'];
        final streams = <String, ReplayState>{};
        final results = <Map<String, dynamic>?>[];
        for (final wire in wires) {
          results.add(
            await _receive(
              wire,
              state: state,
              replay: streams,
              automaticEvents: automaticEvents,
            ),
          );
        }
        final saved = protocolMap(state['streams'] ?? <String, dynamic>{});
        for (final entry in streams.entries) {
          saved[entry.key] = entry.value.toJson();
        }
        state['streams'] = saved;
        reconciled = before != state['membershipConfirmed'];
        return results;
      });
      // Each r7 trace belongs to the whole durable page, including events
      // verified before a later envelope or the shared commit can fail.
      for (final event in automaticEvents) {
        event.finish();
      }
      if (reconciled) {
        trustedAddEvent('membership_reconciled', binding: store.binding);
      }
      return results;
    } on Object catch (error) {
      for (final event in automaticEvents) {
        event.failed(error);
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>?> _receive(
    List<int> wire, {
    Map<String, dynamic>? state,
    Map<String, ReplayState>? replay,
    List<AddAutoTrace>? automaticEvents,
  }) async {
    final watch = Stopwatch()..start();
    final crypto = Stopwatch();
    final admission = Stopwatch();
    var stage = 'envelope';
    var membershipReconciled = false;
    AddAutoTrace? automaticEvent;
    try {
      Future<Map<String, dynamic>?> admit(Map<String, dynamic> state) async {
        await store.requireAddCodeAdmission(state);
        final list = protocolMap(state['list']);
        final envelope = protocolMap(parseCanonical(wire, maxBytes: 600000));
        stage = 'crypto';
        crypto.start();
        final payload = protocolMap(
          await openEnvelope(envelope, endpoint, await _recipient(list), list),
        );
        if (payload['operation'] == 'trusted_add_auto_device_added') {
          automaticEvent = AddAutoTrace(
            AddAutoOperation.notice,
            AddAutoSide.survivor,
            phase: AddAutoPhase.eventPending,
          );
        } else if (payload['operation'] == 'protocol_result' &&
            state['r7Offer'] is Map) {
          automaticEvent = AddAutoTrace(
            AddAutoOperation.negotiate,
            AddAutoSide.survivor,
          );
        }
        if (automaticEvent != null) automaticEvents?.add(automaticEvent!);
        crypto.stop();
        admission.start();
        stage = 'stream_shape';
        final h = protocolMap(envelope['header']);
        final digest = hex(await sha256(wire));
        final streams = protocolMap(state['streams'] ?? <String, dynamic>{});
        final sender = h['sender'] as String;
        final stream =
            replay?[sender] ??
            (streams[sender] == null
                ? ReplayState(epoch: h['epoch'] as int)
                : ReplayState.fromJson(
                    protocolMap(streams[sender]),
                    previous: _replay[sender],
                  ));
        _replay.removeWhere(
          (id, _) => !streams.containsKey(id) && id != sender,
        );
        _replay[sender] = stream;
        if (replay != null) replay[sender] = stream;
        final result = stream.accept(
          h['epoch'] as int,
          h['seq'] as int,
          h['id'] as String,
          digest,
        );
        // The chain alone is owner authorization. A connector-signed envelope
        // encrypted to its new keys additionally proves server adoption, even
        // when membership_result was lost or follows device_scope in a batch.
        membershipReconciled =
            sender == list['body']['connector']['id'] &&
            await _confirmMembership(state);
        if (result == 'duplicate') {
          admission.stop();
          return null;
        }
        if (payload['kind'] == 'delivery_ack') {
          exact(payload, [
            'kind',
            'epoch',
            'sender',
            'through',
            'envelope_id',
            'envelope_hash',
          ]);
          requireInteger(payload['through'], 1);
          requireHex(payload['sender'], 16);
          requireHex(payload['envelope_id'], 16);
          requireHex(payload['envelope_hash'], 32);
          if (payload['epoch'] != h['epoch']) protocolFail('stale_epoch');
          if (payload['sender'] == endpoint) {
            final outbox = List<Map<String, dynamic>>.from(
              state['outbox'] as List? ?? [],
            );
            final acked = Map<String, int>.from(state['acked'] as Map? ?? {});
            final receipts = Map<String, dynamic>.from(
              state['ackReceipts'] as Map? ?? {},
            );
            DeliveryState(
              h['epoch'] as int,
              endpoint,
              outbox,
              acked: acked,
              receipts: receipts,
            ).accept(sender, payload);
            state['acked'] = acked;
            state['ackReceipts'] = receipts;
          } else {
            // Broadcast ACKs name one upstream device. Other devices consume only
            // their shared stream position; they cannot validate that peer's outbox.
            final body = protocolMap(list['body']);
            if (sender != body['connector']['id']) {
              throw const DeliveryCheckFailure(
                'invalid_shape',
                'ack_sender_mismatch',
              );
            }
            if (!(body['devices'] as List).any(
              (d) => d['id'] == payload['sender'],
            )) {
              throw const DeliveryCheckFailure(
                'invalid_shape',
                'unknown_ack_device',
              );
            }
          }
        } else {
          stage = 'payload_shape';
          validatePayload(payload, sender);
          if (payload['operation'] == 'protocol_result' &&
              sender == list['body']['connector']['id']) {
            final offered = state['r7Offer'];
            final self = (list['body']['devices'] as List).where(
              (d) => d['id'] == endpoint,
            );
            if (offered is Map &&
                offered['request_id'] == payload['request_id'] &&
                offered['list_hash'] == state['listHash'] &&
                offered['endpoint'] == endpoint &&
                self.length == 1 &&
                offered['sign_key'] == self.single['sign_key']) {
              if ((payload['body']['capabilities'] as List).contains(
                trustedAddAutoCapability,
              )) {
                state['r7Negotiated'] = Map<String, dynamic>.from(offered);
              } else {
                state.remove('r7Negotiated');
              }
            }
          }
          if (payload['operation'] == 'trusted_add_auto_device_added') {
            stage = 'add_auto_event';
            await TrustedAddAutoEvent.receive(
              state,
              payload,
              sender: sender,
              endpoint: endpoint,
            );
          }
          final inbox = List<dynamic>.from(state['inbox'] as List? ?? []);
          final ciphertextOnly = ciphertextOnlyOperations.contains(
            payload['operation'],
          );
          inbox.add({
            'envelope': envelope,
            'payload': ciphertextOnly
                ? {...payload, 'body': <String, dynamic>{}}
                : payload,
            'hash': digest,
            if (ciphertextOnly) 'ciphertextOnly': true,
          });
          state['inbox'] = inbox;
          // Caller schedules/coalesces this receipt. ACK-only traffic creates none.
          state['pendingAck'] = {
            'kind': 'delivery_ack',
            'epoch': h['epoch'],
            'sender': sender,
            'through': h['seq'],
            'envelope_id': h['id'],
            'envelope_hash': digest,
          };
        }
        if (replay == null) {
          streams[sender] = stream.toJson();
          state['streams'] = streams;
        }
        admission.stop();
        return payload;
      }

      final received = await (state == null
          ? store.transaction(admit)
          : admit(state));
      if (state == null) automaticEvent?.finish();
      if (membershipReconciled && state == null) {
        trustedAddEvent('membership_reconciled', binding: store.binding);
      }
      return received;
    } on FormatException catch (error) {
      automaticEvent?.failed(error);
      // Owner retirement is settled by the caller's bounded request diagnostic;
      // wrapping it here would turn expected cancellation into a decode failure.
      if (error is AsyncOperationCancelledException) rethrow;
      final decodedStage = error is E2eDecodeException ? error.stage : stage;
      e2eConnectDegraded(decodedStage, error, store.binding);
      if (error is ProtocolStateLimitException) rethrow;
      throw E2eDecodeException(decodedStage, error);
    } on Object catch (error) {
      // The identified r7 operation owns failures through native durability.
      // Other operations retain their existing caller-owned diagnostics.
      automaticEvent?.failed(error);
      rethrow;
    } finally {
      crypto.stop();
      admission.stop();
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('mailbox_receive'),
          'gateway': LogValue.ref(LogRef.gateway(store.binding)),
          'durationMs': LogValue.elapsed(watch.elapsed),
          'cryptoMs': LogValue.elapsed(crypto.elapsed),
          'admissionMs': LogValue.elapsed(admission.elapsed),
          'storeMs': LogValue.elapsed(
            watch.elapsed - crypto.elapsed - admission.elapsed,
          ),
        },
      );
    }
  }

  /// Allocation, sealing and exact-byte outbox commit are one durable mutation.
  Future<List<int>> queue(Map<String, dynamic> payload, {required int now}) {
    final body = payload['body'];
    final automatic =
        payload['operation'] is String &&
        ((payload['operation'] as String).startsWith('trusted_add_auto_') ||
            payload['operation'] == 'protocol' &&
                body is Map &&
                body['accept'] is List &&
                (body['accept'] as List).contains(trustedAddAutoCapability));
    if (automatic) {
      return traceAddAuto(
        AddAutoOperation.negotiate,
        AddAutoSide.survivor,
        () => _queue(payload, now: now),
      );
    }
    return _queue(payload, now: now);
  }

  Future<List<int>> _queue(Map<String, dynamic> payload, {required int now}) =>
      store.transaction((state) async {
        await store.requireAddCodeAdmission(state);
        final list = protocolMap(state['list']);
        await _activate(list, state['owner'] as String);
        final b = protocolMap(list['body']);
        if (state['mode'] != 'e2e_v1') protocolFail('downgrade_refused');
        final endpoints = [b['connector'], ...b['devices'] as List];
        if (!endpoints.any((d) => d['id'] == endpoint)) {
          protocolFail('untrusted_signer');
        }
        if (payload['kind'] != 'delivery_ack') {
          validatePayload(payload, endpoint);
        }
        if (const {
          'trusted_add_auto_authorization_get',
          'trusted_add_auto_cancel',
        }.contains(payload['operation'])) {
          final accepted = state['r7AcceptedIdentity'];
          final self = endpoints.singleWhere((d) => d['id'] == endpoint);
          final op = state['addAuto'];
          final cancel = payload['operation'] == 'trusted_add_auto_cancel';
          final group = cancel
              ? payload['body']['body']['group_id']
              : payload['body']['group_id'];
          // Rollback preserves saved reads/cleanup, never an unsolicited route
          // to an old connector or a new incoming owner-authorization witness.
          if (accepted is! Map ||
              accepted['endpoint'] != endpoint ||
              accepted['sign_key'] != self['sign_key'] ||
              op is! Map ||
              op['owner'] != true ||
              op['group'] != group ||
              op['creation']?['request']?['body']?['requester'] != endpoint ||
              !cancel &&
                  (op['intent'] != op['generation'] || op['fence'] != null)) {
            protocolFail('intent_invalidated');
          }
        }
        if (payload['operation'] == 'protocol' &&
            !addAutoEnabled &&
            (payload['body']['accept'] as List).contains(
              trustedAddAutoCapability,
            )) {
          final accepted = state['r7AcceptedIdentity'];
          final self = endpoints.singleWhere((d) => d['id'] == endpoint);
          if (accepted is! Map ||
              accepted['endpoint'] != endpoint ||
              accepted['sign_key'] != self['sign_key']) {
            protocolFail('upgrade_required');
          }
        }
        final outbox = List<dynamic>.from(state['outbox'] as List? ?? []);
        final requestId = payload['kind'] == 'app_v3'
            ? payload['request_id'] as String
            : null;
        final requestHash = hex(await sha256(canonical(payload)));
        final requests = protocolMap(
          state['pendingRequests'] ?? <String, dynamic>{},
        );
        if (requestId != null) {
          final pending = requests[requestId];
          if (pending != null &&
              (pending['requestHash'] != requestHash ||
                  pending['epoch'] != b['epoch'])) {
            protocolFail('idempotency_conflict');
          }
          final retries = outbox.where((r) => r['requestId'] == requestId);
          if (retries.isNotEmpty) {
            final saved = retries.first;
            if (retries.any((r) => r['requestHash'] != requestHash)) {
              protocolFail('idempotency_conflict');
            }
            final credentialRetry =
                payload['operation'] == 'agent_credentials_v1' &&
                !const {
                  'status',
                  'providers',
                  'oauth_poll',
                }.contains(payload['body']['command']);
            final offerRetry = payload['operation'] == 'pair_offer';
            if (!credentialRetry && !offerRetry) {
              return unhex(saved['wire'] as String);
            }
            // A delivery ACK or a consumed late result can leave no reply to
            // fetch. A new ordered envelope reaches the connector's immutable
            // request-ID receipt; replaying the old wire cannot dispatch it.
            if (offerRetry) {
              trustedAddEvent('offer_retried', binding: store.binding);
            }
          }
        }
        final self = endpoints.singleWhere((d) => d['id'] == endpoint);
        final negotiated = state['r7Negotiated'];
        if (const {
          'trusted_add_auto_offer',
          'trusted_add_auto_approve',
        }.contains(payload['operation'])) {
          if (!addAutoEnabled ||
              negotiated is! Map ||
              negotiated['endpoint'] != endpoint ||
              negotiated['sign_key'] != self['sign_key'] ||
              negotiated['list_hash'] != state['listHash']) {
            protocolFail('upgrade_required');
          }
        }
        if (payload['operation'] == 'protocol') {
          final accepting = (payload['body']['accept'] as List).contains(
            trustedAddAutoCapability,
          );
          // Decoder rights survive withdrawal and creation-flag rollback;
          // current-head mutation authority waits for the matching reply.
          state.remove('r7Negotiated');
          state.remove('r7Offer');
          if (accepting) {
            state['r7AcceptedIdentity'] = {
              'endpoint': endpoint,
              'sign_key': self['sign_key'],
            };
            state['r7Offer'] = {
              'endpoint': endpoint,
              'sign_key': self['sign_key'],
              'list_hash': state['listHash'],
              'request_id': requestId,
            };
          }
        }
        final seq = (state['sendThrough'] as int? ?? 0) + 1;
        requireInteger(seq, 1);
        final targets = endpoint == b['connector']['id']
            ? b['devices'] as List
            : [b['connector']];
        final encoded = canonical(payload);
        var bucket = 1024;
        while (bucket < encoded.length + 4 && bucket < 262144) {
          bucket *= 2;
        }
        final used = List<String>.from(state['sentIds'] as List? ?? []);
        var id = hex(randomBytes(16));
        while (used.contains(id)) {
          id = hex(randomBytes(16));
        }
        final h = <String, dynamic>{
          'v': 1,
          'mode': 'e2e_v1',
          'binding': b['binding'],
          'epoch': b['epoch'],
          'sender': endpoint,
          'seq': seq,
          'id': id,
          'time': now,
          'notify_class': 'silent',
          'bucket': bucket,
          'nonce': hex(randomBytes(12)),
          'recipients': [
            for (final t in targets) {'id': t['id'], 'key_id': t['key_id']},
          ],
        };
        final wire = canonical(await buildEnvelope(h, payload, list, sign));
        outbox.add({
          if (requestId != null) ...{
            'requestId': requestId,
            'requestHash': requestHash,
          },
          'seq': seq,
          'id': id,
          'hash': hex(await sha256(wire)),
          'recipients': targets.map((d) => d['id']).toList(),
          'wire': hex(wire),
        });
        state['outbox'] = outbox;
        if (requestId != null) {
          requests[requestId] = {
            'requestHash': requestHash,
            'epoch': b['epoch'],
          };
          state['pendingRequests'] = requests;
        }
        state['sendThrough'] = seq;
        state['sentIds'] = [...used, id];
        return wire;
      });

  /// A signed hint records only a separate receipt; it never skips a stream.
  Future<String> recovery(Map<String, dynamic> hint) => store.transaction((
    state,
  ) async {
    final seen = Set<String>.from(state['recovery'] as List? ?? []);
    final result = await checkRecovery(hint, protocolMap(state['list']), seen);
    state['recovery'] = seen.toList();
    return result;
  });

  Future<HpkeRecipient> _recipient(Map<String, dynamic> list) async {
    final authority = keys;
    if (authority == null) return recipientKey;
    // List commit comes first. A crash before key activation is repaired here.
    await _activate(list, list['body']['owner_key'] as String);
    final device = (list['body']['devices'] as List).singleWhere(
      (device) => device['id'] == endpoint,
    );
    return authority.recipient(expectedDevice: protocolMap(device));
  }

  /// The public management path never calls receive or touches old progress.
  Future<String> recoveryExchange(Map<String, dynamic> exchange) async {
    final result = await store.transaction(
      (state) => _acceptRecovery(state, exchange),
    );
    await _settleRecoveryKeys(exchange['body']['plan_id'] as String);
    return result;
  }

  /// Enforce the outer bound before decoding attacker-controlled bytes.
  Future<String> receiveRecovery(List<int> wire) async {
    final frame = protocolMap(parseCanonical(wire, maxBytes: 66 * 1024));
    exact(frame, ['type', 'exchange']);
    if (frame['type'] != 'recovery_exchange') protocolFail('invalid_shape');
    return recoveryExchange(protocolMap(frame['exchange']));
  }

  Future<List<String>> receiveRecoveryBatch(List<int> wire) async {
    final batch = protocolMap(parseCanonical(wire, maxBytes: 1048576));
    exact(batch, ['type', 'exchanges']);
    final frames = batch['exchanges'];
    if (batch['type'] != 'recovery_batch' || frames is! List) {
      protocolFail('invalid_shape');
    }
    if (frames.length > 35) protocolFail('limit_exceeded');
    final results = await store.transaction(
      (state) async => [
        for (final f in frames) await _acceptRecovery(state, protocolMap(f)),
      ],
    );
    for (final f in frames) {
      await _settleRecoveryKeys(f['body']['plan_id'] as String);
    }
    return results;
  }

  /// Returns exact accepted public frames, including terminal receipts.
  Future<Map<String, dynamic>> recoveryFetch(int epoch, {String? planId}) =>
      store.transaction((state) async {
        requireInteger(epoch, 1);
        if (planId != null) requireHex(planId, 16);
        final plans = protocolMap(
          state['recoveryPlans'] ?? <String, dynamic>{},
        );
        final id = planId ?? state['activeMembership']?['plan_id'];
        final saved = plans[id];
        final frames = saved == null
            ? <Map<String, dynamic>>[]
            : RecoveryStore(
                protocolMap(saved['list']),
                protocolMap(saved['state']),
              ).frames;
        if (saved != null && saved['list']['body']['epoch'] != epoch) {
          protocolFail('stale_epoch');
        }
        final batch = <String, dynamic>{
          'type': 'recovery_batch',
          'exchanges': frames,
        };
        if (frames.length > 35 || canonical(batch).length > 1048576) {
          protocolFail('limit_exceeded');
        }
        return batch;
      });

  Future<String> _acceptRecovery(
    Map<String, dynamic> state,
    Map<String, dynamic> exchange,
  ) async {
    final b = protocolMap(exchange['body']);
    requireHex(b['plan_id'], 16);
    final id = b['plan_id'] as String;
    final plans = protocolMap(state['recoveryPlans'] ?? <String, dynamic>{});
    // An ID cannot change meaning by being moved to another plan or epoch.
    for (final entry in plans.entries) {
      if (entry.key != id &&
          (entry.value['state']['receipts'] as List).any(
            (r) => r[0] == b['id'],
          )) {
        protocolFail('idempotency_conflict');
      }
    }
    final old = plans[id];
    final predecessor = protocolMap(old == null ? state['list'] : old['list']);
    final recovery = RecoveryStore(
      predecessor,
      old == null ? null : protocolMap(old['state']),
    );
    final result = await recovery.accept(exchange);
    if (result == 'duplicate') return result;
    final active = state['activeMembership'];
    final previous = hex(await sha256(canonical(predecessor)));
    if (state['listHash'] != previous ||
        (active != null && active['plan_id'] != id)) {
      protocolFail('revision_conflict');
    }
    if (b['kind'] == 'plan') {
      if (plans.values.any(
        (v) =>
            v['state']['plan']['clientActionId'] ==
            recovery.plan!['clientActionId'],
      )) {
        protocolFail('idempotency_conflict');
      }
      state['activeMembership'] = {'plan_id': id, 'previous': previous};
    }
    if (result == 'committed') {
      await pinDeviceList(
        state,
        recovery.committed!,
        state['owner'] as String,
        recoveryPlanId: id,
      );
    }
    if (recovery.terminal) state.remove('activeMembership');
    plans[id] = {'list': predecessor, 'state': recovery.toJson()};
    state['recoveryPlans'] = plans;
    return result;
  }

  Future<void> _settleRecoveryKeys(String planId) async {
    final authority = keys;
    if (authority == null) return;
    await store.transaction((state) async {
      final saved = state['recoveryPlans']?[planId];
      if (saved == null) return;
      if (saved['state']['cancelled'] == true) {
        await authority.cancelRotation(planId, onlyIfMatching: true);
      } else if (saved['state']['committed'] != null &&
          state['listHash'] ==
              hex(await sha256(canonical(saved['state']['committed'])))) {
        await authority.activate(
          protocolMap(state['list']),
          state['owner'] as String,
        );
      }
    });
  }

  /// Save the fresh private key before publishing the double-signed proposal.
  Future<Map<String, dynamic>> proposeRecovery(String planId) =>
      store.transaction((state) async {
        requireHex(planId, 16);
        final authority = keys;
        if (authority == null) protocolFail('invalid_key');
        final saved = state['recoveryPlans']?[planId];
        if (saved == null || state['activeMembership']?['plan_id'] != planId) {
          protocolFail('revision_conflict');
        }
        final recovery = RecoveryStore(
          protocolMap(saved['list']),
          protocolMap(saved['state']),
        );
        final existing = recovery.frames.where(
          (f) =>
              f['body']['kind'] == 'proposal' &&
              f['body']['sender'] == endpoint,
        );
        if (existing.isNotEmpty) return existing.single;
        for (final entry in (state['recoveryPlans'] as Map).entries) {
          if (entry.value['state']['cancelled'] == true) {
            await authority.cancelRotation(
              entry.key as String,
              onlyIfMatching: true,
            );
          }
        }
        await authority.activate(
          protocolMap(state['list']),
          state['owner'] as String,
        );
        final p = recovery.plan!;
        if ((p['remove'] as List).contains(endpoint)) protocolFail('forbidden');
        final proposal = await authority.proposeRotation(
          planId,
          p['next_epoch'] as int,
          p['previous'] as String,
        );
        final body = {
          'v': 1,
          'binding': store.binding,
          'epoch': saved['list']['body']['epoch'],
          'list_hash': p['previous'],
          'sender': endpoint,
          'id': hex(randomBytes(16)),
          'plan_id': planId,
          'kind': 'proposal',
          'payload': proposal,
        };
        final frame = <String, dynamic>{
          'body': body,
          'signature': hex(
            (await sign([
              ...domain('recovery-exchange'),
              ...canonical(body),
            ])).bytes,
          ),
        };
        await _acceptRecovery(state, frame);
        return frame;
      });

  /// A blob proof consumes its nonce in the same durable admission transaction.
  Future<String> authorizeBlob(
    Map<String, dynamic> proof,
    Map<String, dynamic> session,
    Map<String, dynamic> request,
    String publicKey,
    int now,
  ) => store.transaction((state) async {
    final nonces = protocolMap(state['blobNonces'] ?? <String, dynamic>{});
    final used = Set<String>.from(nonces[session['id']] as List? ?? []);
    final result = await checkBlob(
      proof,
      session,
      request,
      publicKey,
      used,
      now,
    );
    nonces[session['id'] as String] = used.toList();
    state['blobNonces'] = nonces;
    return result;
  });
}
