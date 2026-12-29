// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../e2e/protocol/protocol.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

import 'hermes_e2e_payload.dart';

export 'hermes_e2e_payload.dart';

/// The mailbox gets sealed envelopes only. It has no application/preview API.
abstract interface class HermesMailbox {
  Future<void> publish(List<int> envelope);
}

/// One foreground owner per binding. The protected inbox bridges a crash
/// between authenticated admission and the existing conversation repository.
final class HermesE2eTransport {
  HermesE2eTransport({
    required this.protocol,
    required this.mailbox,
    this.monotonicNow,
    this.publishRefusal = false,
  });
  final ProtocolClient protocol;
  final HermesMailbox mailbox;

  /// Whether this socket negotiated `mailbox_publish_refusal_v1`.
  final bool publishRefusal;
  final int Function()? monotonicNow;
  final _elapsed = Stopwatch()..start();
  int? _ackSince;
  int _unacknowledged = 0;
  int get _now => monotonicNow?.call() ?? _elapsed.elapsedMilliseconds;
  final _publications = <String, ({String hash, int? retainedUntil})>{};

  /// Stored only avoids redundant copies on this socket. It cannot settle the
  /// durable outbox, an App request, or any cryptographic delivery obligation.
  void stored(Map<String, dynamic> frame) {
    exact(frame, ['type', 'id', 'hash', 'expires']);
    requireHex(frame['id'], 16);
    requireHex(frame['hash'], 32);
    requireInteger(frame['expires']);
    final pending = _publications[frame['id']];
    if (pending == null) return;
    if (pending.hash != frame['hash']) protocolFail('receipt_mismatch');
    // Use a bounded elapsed witness. A remote retention claim or a wall-clock
    // change must not suppress exact replay indefinitely after a lost ACK.
    final remaining =
        ((frame['expires'] as int) - DateTime.now().millisecondsSinceEpoch)
            .clamp(0, 60000);
    _publications[frame['id'] as String] = (
      hash: pending.hash,
      retainedUntil: _now + remaining,
    );
  }

  String? _refused;

  /// A negotiated relay names the envelope its stream fence refused. Only a
  /// submission still outstanding on this socket, with the same signed
  /// envelope hash, can own that refusal; any other frame is a relay fault.
  void refused(Map<String, dynamic> frame) {
    if (!publishRefusal) protocolFail('invalid_shape');
    exact(frame, ['type', 'code', 'id', 'hash']);
    requireHex(frame['id'], 16);
    requireHex(frame['hash'], 32);
    if (frame['code'] != 'idempotency_conflict') protocolFail('invalid_shape');
    final pending = _publications[frame['id']];
    if (pending == null ||
        pending.retainedUntil != null ||
        pending.hash != frame['hash']) {
      protocolFail('receipt_mismatch');
    }
    _refused = frame['id'] as String;
  }

  /// Seals published on this socket whose stored receipt has not arrived yet.
  int get unreceiptedPublications =>
      _publications.values.where((p) => p.retainedUntil == null).length;

  /// Isolated publications of one candidate before it rejoins normal
  /// publication. The count lives on the outbox row, so restarts keep it.
  static const isolatedPublicationLimit = 3;

  /// One bounded relay read. The relay answers publications in order, so a
  /// candidate still unanswered after this on a live socket spends its try.
  static const isolatedPublicationWait = Duration(seconds: 15);
  final _isolatedAt = <String, int>{};
  bool _isolationAnnounced = false;

  /// Rows that may still be published: unacknowledged and never refused.
  static List<dynamic> _publishable(Map<String, dynamic> state) {
    final connector = state['list']['body']['connector']['id'];
    final through = (state['acked']?[connector] as int?) ?? 0;
    return [
      for (final row in state['outbox'] as List? ?? [])
        // A relay-refused seal can never be admitted again. It stays only
        // as delivery evidence; its owner fails instead of retrying.
        if ((row['seq'] as int) > through && row['mailboxConflict'] != true)
          row,
    ];
  }

  /// A bare relay refusal names no envelope. Only the sole seal on this socket
  /// still lacking a stored receipt can own it; anything else is a guess.
  /// A refusal named through [refused] is that sole candidate directly.
  /// The row keeps its hash/sequence proof for a late authenticated ACK, but
  /// loses automatic retry, and its request fails rather than resealing.
  /// Several candidates are isolated instead: [flush] then publishes them
  /// one at a time, so the next refusal names exactly one of them.
  Future<String?> retireRefusedPublication() async {
    final named = _refused;
    _refused = null;
    final unreceipted = {
      if (named != null)
        named
      else
        for (final entry in _publications.entries)
          if (entry.value.retainedUntil == null) entry.key,
    };
    final outcome = await protocol.store
        .transaction<
          ({bool retired, String? request, int isolated, bool ended})
        >((state) async {
          final rows = [
            for (final row in _publishable(state))
              if (unreceipted.contains(row['id'])) row,
          ];
          if (unreceipted.length > 1) {
            for (final row in rows) {
              row['mailboxIsolation'] ??= 0;
            }
            if (rows.isNotEmpty) state['mailboxIsolating'] = true;
            return (
              retired: false,
              request: null,
              isolated: rows.length,
              ended: false,
            );
          }
          if (rows.length != 1) {
            return (retired: false, request: null, isolated: 0, ended: false);
          }
          final row = rows.single;
          final request = row['requestId'] as String?;
          if (request != null) {
            state['pendingRequests']?[request]?['mailboxConflict'] = true;
          }
          row['mailboxConflict'] = true;
          row.remove('mailboxIsolation');
          return (
            retired: true,
            request: request,
            isolated: 0,
            ended: _endIsolation(state),
          );
        });
    if (outcome.retired) _publications.remove(unreceipted.single);
    if (outcome.isolated > 0) {
      _recordPublicationMode(
        single: true,
        count: outcome.isolated,
        reason: 'refusal_unattributed',
      );
    } else {
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('mailbox_publication'),
          'state': LogValue.token(
            outcome.retired ? 'refusal_retired' : 'refusal_uncorrelated',
          ),
          'count': LogValue.count(unreceipted.length),
          if (named != null) 'reason': LogValue.token('refusal_named'),
          'gateway': LogValue.ref(LogRef.gateway(protocol.store.binding)),
          if (outcome.request case final request?)
            'requestId': LogValue.ref(LogRef.opaque(request)),
        },
      );
    }
    if (outcome.ended) {
      _recordPublicationMode(single: false, count: 0, reason: 'attributed');
    }
    return outcome.request;
  }

  /// The mode outlives restarts through this marker, so its end is logged
  /// even when the last candidate simply left the outbox with an ACK.
  static bool _endIsolation(Map<String, dynamic> state) {
    if (state['mailboxIsolating'] != true ||
        _publishable(state).any((row) => row['mailboxIsolation'] != null)) {
      return false;
    }
    state.remove('mailboxIsolating');
    return true;
  }

  void _recordPublicationMode({
    required bool single,
    required int count,
    required String reason,
  }) {
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'operation': LogValue.token('mailbox_publication_mode'),
        'state': LogValue.token(single ? 'single' : 'normal'),
        'count': LogValue.count(count),
        'reason': LogValue.token(reason),
        'gateway': LogValue.ref(LogRef.gateway(protocol.store.binding)),
      },
    );
  }

  /// Persist before publish. Credential retries reseal the same request ID/body
  /// to reach its connector receipt. Storage receipts are never application ACKs.
  Future<List<int>> enqueue(
    String operation,
    Map<String, dynamic> body, {
    String? requestId,
    Map<String, Object?>? resultOwner,
  }) async {
    final id = requestId ?? hex(randomBytes(16));
    requireHex(id, 16);
    final payload = await protocol.store.transaction((state) async {
      if (state['mode'] != 'e2e_v1') {
        protocolFail('downgrade_refused');
      }
      if (state['activeMembership'] != null ||
          state['deviceChange']?['candidate'] != null &&
              !operation.startsWith('membership_') &&
              operation != 'app_ack') {
        protocolFail('revision_conflict');
      }
      final payload = hermesE2eRequestPayload(
        id,
        operation,
        body,
        protocolMap(state['appScope']),
      );
      if (resultOwner != null) {
        final epoch = state['list']['body']['epoch'];
        final owners = protocolMap(
          state['durableResultOwners'] ?? <String, dynamic>{},
        );
        final hash = hex(await sha256(canonical(payload)));
        final pending = state['pendingRequests']?[id];
        final previous = owners[id];
        final owner = {
          'operation': operation,
          'epoch': epoch,
          'hash': hash,
          'body': body,
          'fence': resultOwner,
        };
        // Register before queueing. A registration alone has no authority:
        // the reader also requires the fingerprint written by protocol.queue.
        if (previous != null &&
            pending != null &&
            (previous['epoch'] != epoch ||
                previous['hash'] != hash ||
                previous['operation'] != operation)) {
          protocolFail('idempotency_conflict');
        }
        // Keep admitted replies on the durable settlement path. Later replies
        // to reclaimed cursor ACKs can still use their pending request hash.
        final admittedRequestIds = <String>{
          if (operation == 'app_ack')
            for (final row in state['inbox'] as List? ?? const [])
              if (row['payload']['request_id'] case final String requestId)
                requestId,
        };
        owners.removeWhere(
          (key, saved) =>
              key != id &&
              (saved['epoch'] != epoch ||
                  state['pendingRequests']?[key] == null ||
                  operation == 'app_ack' &&
                      saved['operation'] == 'app_ack' &&
                      !admittedRequestIds.contains(key)),
        );
        owners[id] = owner;
        state['durableResultOwners'] = owners;
      }
      return payload;
    });
    return protocol.queue(payload, now: DateTime.now().millisecondsSinceEpoch);
  }

  Future<void> flush() async {
    final plan = await protocol.store.transaction((state) async {
      await protocol.store.requireAddCodeAdmission(state);
      if (state['mode'] != 'e2e_v1') {
        protocolFail('downgrade_refused');
      }
      final rows = _publishable(state);
      final isolated = [
        for (final row in rows)
          if (row['mailboxIsolation'] != null) row,
      ];
      bool unanswered(Object? id) {
        final at = _isolatedAt[id];
        return at != null &&
            _now - at >= isolatedPublicationWait.inMilliseconds;
      }

      // A stored receipt clears a candidate. One that used its isolated
      // publications rejoins normal publication rather than waiting forever.
      var stored = 0;
      var exhausted = 0;
      for (final row in isolated) {
        final publication = _publications[row['id']];
        if (publication?.retainedUntil != null) {
          stored++;
        } else if ((publication == null || unanswered(row['id'])) &&
            (row['mailboxIsolation'] as int) >= isolatedPublicationLimit) {
          exhausted++;
        } else {
          continue;
        }
        row.remove('mailboxIsolation');
      }
      final remaining = [
        for (final row in isolated)
          if (row['mailboxIsolation'] != null) row,
      ];
      // While isolating, a refusal must find exactly one unreceipted seal on
      // this socket. Hold everything else until the candidate is attributed.
      final inFlight = rows.any((row) {
        final publication = _publications[row['id']];
        return publication != null &&
            publication.retainedUntil == null &&
            !unanswered(row['id']);
      });
      final next = remaining.isEmpty || inFlight ? null : remaining.first;
      if (next != null) {
        next['mailboxIsolation'] = (next['mailboxIsolation'] as int) + 1;
        state['mailboxIsolating'] = true;
      }
      return (
        rows: [
          for (final row in rows)
            (
              id: row['id'] as String,
              hash: row['hash'] as String,
              wire: row['wire'] as String,
              publish: remaining.isEmpty || identical(row, next),
              isolated: identical(row, next),
            ),
        ],
        stored: stored,
        exhausted: exhausted,
        remaining: remaining.length,
        ended: _endIsolation(state),
      );
    });
    final rows = plan.rows;
    final ids = rows.map((row) => row.id).toSet();
    _publications.removeWhere((id, _) => !ids.contains(id));
    _isolatedAt.removeWhere((id, _) => !ids.contains(id));
    _recordIsolation(
      stored: plan.stored,
      exhausted: plan.exhausted,
      remaining: plan.remaining,
      ended: plan.ended,
    );
    var retained = 0;
    for (final row in rows) {
      final previous = _publications[row.id];
      if (previous != null && previous.hash != row.hash) {
        protocolFail('idempotency_conflict');
      }
      if (!row.publish) continue;
      if (previous?.retainedUntil case final until? when until > _now) {
        retained++;
        continue;
      }
      _publications[row.id] = (hash: row.hash, retainedUntil: null);
      if (row.isolated) _isolatedAt[row.id] = _now;
      await mailbox.publish(unhex(row.wire));
    }
    if (retained > 0) {
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('mailbox_publication'),
          'state': LogValue.token('retained'),
          'count': LogValue.count(retained),
        },
      );
    }
  }

  void _recordIsolation({
    required int stored,
    required int exhausted,
    required int remaining,
    required bool ended,
  }) {
    if (stored > 0) {
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'stage': LogValue.token('mailbox_publication'),
          'state': LogValue.token('isolated_stored'),
          'count': LogValue.count(stored),
          'gateway': LogValue.ref(LogRef.gateway(protocol.store.binding)),
        },
      );
    }
    if (exhausted > 0) {
      const error = FormatException('publication_unattributed');
      AppLogger.instance.event(
        LogEvents.apiHermesConnectDegraded,
        fields: {
          'stage': LogValue.token('mailbox_publication'),
          'state': LogValue.token('isolation_exhausted'),
          'count': LogValue.count(exhausted),
          'gateway': LogValue.ref(LogRef.gateway(protocol.store.binding)),
          'reason': LogValue.token('publication_unattributed'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.hermesMailboxUnavailable,
          ),
        },
      );
    }
    if (ended) {
      _recordPublicationMode(
        single: false,
        count: 0,
        reason: exhausted > 0
            ? 'exhausted'
            : stored > 0
            ? 'attributed'
            : 'acknowledged',
      );
    } else if (remaining > 0 && !_isolationAnnounced) {
      // Startup/reconnect value of the mode: this socket isolates from its
      // first publication, including after a restart during the mode.
      _isolationAnnounced = true;
      _recordPublicationMode(single: true, count: remaining, reason: 'resumed');
    }
  }

  Future<void> receive(List<int> wire) async {
    final p = await protocol.receive(wire);
    await _received(p);
  }

  /// Batch admission commits before any scope or delivery acknowledgement.
  Future<void> receiveBatch(List<List<int>> wires) async {
    final payloads = await protocol.receiveBatch(wires);
    for (final payload in payloads) {
      await _received(payload);
    }
  }

  Future<void> _received(Map<String, dynamic>? p) async {
    if (p == null || p['kind'] == 'delivery_ack') {
      return;
    }
    _ackSince ??= _now;
    _unacknowledged++;
    if (p['operation'] == 'device_scope' &&
        p['body']['endpoint'] == protocol.endpoint) {
      await protocol.store.transaction((state) async {
        state['appScope'] = p['body']['scope'];
      });
    }
  }

  /// Includes work admitted before a process restart. Call [applied] only after
  /// the repository transaction succeeds; its own event IDs make retries safe.
  Future<List<Map<String, dynamic>>> pending() =>
      protocol.store.transaction((state) async {
        final epoch = state['list']['body']['epoch'];
        final rows = List<dynamic>.from(state['inbox'] as List? ?? []);
        final current = <dynamic>[];
        for (final row in rows) {
          if (row['envelope']['header']['epoch'] == epoch) {
            current.add(row);
          } else {
            AppLogger.instance.event(
              LogEvents.apiHermesConnectDegraded,
              fields: {
                'stage': LogValue.token('request_reply'),
                'gateway': LogValue.ref(LogRef.gateway(protocol.store.binding)),
                'state': LogValue.token('dropped'),
                'reason': LogValue.token('stale_epoch'),
                if (row['payload']['request_id'] is String)
                  'requestId': LogValue.ref(
                    LogRef.opaque(row['payload']['request_id'] as String),
                  ),
                'errorRuntimeType': LogValue.errorType(
                  const FormatException('stale_epoch'),
                ),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              },
            );
          }
        }
        state['inbox'] = current;
        return [
          for (final row in current)
            protocolMap(
              jsonDecode(
                jsonEncode(
                  await protocol.inboxPayload(
                    protocolMap(row),
                    protocolMap(state['list']),
                  ),
                ),
              ),
            ),
        ];
      });

  Future<void> applied(Map<String, dynamic> payload) => appliedBatch([payload]);

  /// Settle only successfully applied replies together. A crash before commit
  /// replays the durable inbox through the repository's idempotent event IDs.
  Future<void> appliedBatch(List<Map<String, dynamic>> payloads) =>
      protocol.store.transaction((state) async => _settle(state, payloads));

  /// A mismatched signed reply must not retire the request it attempted to name.
  Future<void> discardMismatchedReply(Map<String, dynamic> payload) =>
      protocol.store.transaction(
        (state) async => _settle(state, [payload], retireRequest: false),
      );

  /// Stream application only changes this state or ephemeral projections.
  /// Deferral and inbox removal share one commit, preserving crash prefixes.
  Future<void> applyStreamBatch(
    List<Map<String, dynamic>> payloads,
    Future<void> Function(List<Map<String, dynamic>>, Map<String, dynamic>)
    apply, {
    required String listHash,
  }) => protocol.store.transaction((state) async {
    if (state['listHash'] != listHash) protocolFail('revision_conflict');
    if (payloads.any((p) => !{'live', 'event'}.contains(p['operation']))) {
      throw ArgumentError('payloads');
    }
    await apply(payloads, state);
    _settle(state, payloads);
  });

  void _settle(
    Map<String, dynamic> state,
    List<Map<String, dynamic>> payloads, {
    bool retireRequest = true,
  }) {
    final encoded = payloads.map(canonicalString).toSet();
    final inbox = List<dynamic>.from(state['inbox'] as List? ?? []);
    inbox.removeWhere(
      (row) => row['ciphertextOnly'] == true
          ? payloads.any(
              (p) =>
                  p['request_id'] == row['payload']['request_id'] &&
                  p['operation'] == row['payload']['operation'],
            )
          : encoded.contains(canonicalString(row['payload'])),
    );
    state['inbox'] = inbox;
    if (!retireRequest) return;
    for (final payload in payloads) {
      final operation = payload['operation'] as String?;
      if (operation == 'error' ||
          operation == 'membership_plan' ||
          (operation?.endsWith('_result') ?? false)) {
        state['pendingRequests']?.remove(payload['request_id']);
        state['durableResultOwners']?.remove(payload['request_id']);
      }
    }
  }

  /// Metadata only: no rejected message content is copied out of the inbox.
  /// Persist BEFORE the repository advances its cursor. A crash between stores
  /// revalidates the event; this receipt never authorizes skipping validation.
  Future<void> quarantineEvent({
    required String eventId,
    required int sequence,
    required String eventKind,
    required String check,
    required Object error,
    bool blocksRecovery = false,
  }) async {
    try {
      await protocol.store.transaction((s) async {
        final receipts = List<dynamic>.from(
          s['quarantinedEvents'] as List? ?? [],
        );
        final epoch = s['list']['body']['epoch'];
        receipts.removeWhere(
          (r) => r['epoch'] == epoch && r['eventId'] == eventId,
        );
        receipts.add({
          'epoch': epoch,
          'eventId': eventId,
          'sequence': sequence,
          'eventKind': eventKind,
          'check': check,
          'blocksRecovery': blocksRecovery,
        });
        // Keep the most recent diagnostics, independent of remote backlog size.
        s['quarantinedEvents'] = receipts
            .skip(receipts.length > 128 ? receipts.length - 128 : 0)
            .toList();
      });
    } on Object catch (storageError) {
      _recordQuarantine(
        eventId,
        eventKind,
        check,
        storageError,
        persisted: false,
        blocksRecovery: blocksRecovery,
      );
      rethrow;
    }
    _recordQuarantine(
      eventId,
      eventKind,
      check,
      error,
      persisted: true,
      blocksRecovery: blocksRecovery,
    );
  }

  void _recordQuarantine(
    String eventId,
    String eventKind,
    String check,
    Object error, {
    required bool persisted,
    required bool blocksRecovery,
  }) {
    AppLogger.instance.event(
      !persisted
          ? LogEvents.apiHermesEventFailed
          : blocksRecovery
          ? LogEvents.apiHermesEventBlocked
          : LogEvents.apiHermesEventDegraded,
      fields: {
        'gateway': LogValue.ref(LogRef.gateway(protocol.store.binding)),
        'eventId': LogValue.ref(LogRef.opaque(eventId)),
        'eventKind': LogValue.token(eventKind),
        'check': LogValue.token(check),
        'recoveryBlocked': LogValue.flag(blocksRecovery),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          persisted
              ? AppErrorCode.hermesRemoteEventRefused
              : AppErrorCode.hermesEventQuarantineFailed,
        ),
      },
    );
  }

  Future<void> acknowledgeDelivery({
    bool flushOutbox = true,
    bool force = false,
  }) async {
    final ack = await protocol.store.transaction((s) async {
      final pending = s['pendingAck'];
      if (pending != null && pending['epoch'] != s['list']['body']['epoch']) {
        // Old-epoch receipts cannot be sent under a fresh signed list.
        s.remove('pendingAck');
        return null;
      }
      return pending;
    });
    if (ack == null) {
      return;
    }
    _ackSince ??= _now;
    if (!force && _unacknowledged < 32 && _now - _ackSince! < 1000) return;
    await protocol.queue(
      protocolMap(ack),
      now: DateTime.now().millisecondsSinceEpoch,
    );
    await protocol.store.transaction((s) async {
      if (canonicalString(s['pendingAck']) == canonicalString(ack)) {
        s.remove('pendingAck');
      }
    });
    _ackSince = null;
    _unacknowledged = 0;
    if (flushOutbox) await flush();
  }
}
