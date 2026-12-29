// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../hermes/hermes_e2e_mailbox.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'protocol/mailbox_auth.dart';
import 'protocol/protocol.dart';

/// A departure has no reader, content key, owner seed, old outbox or app state.
/// Its exact sealed leave can be replayed safely, even after an unknown send.
final class E2eDeparture {
  E2eDeparture({
    required this.journal,
    required this.storeFor,
    required this.connect,
    required this.eraseLocal,
    int Function()? now,
    this.deadline = const Duration(seconds: 10),
  }) : now = now ?? (() => DateTime.now().millisecondsSinceEpoch);

  final SecureProtocolStore journal;
  final SecureProtocolStore Function(String) storeFor;
  final HermesMailboxConnector connect;
  final Future<void> Function(String) eraseLocal;
  final int Function() now;
  final Duration deadline;
  Timer? _timer;
  Future<void>? _running;
  bool _closed = false;
  bool _pendingKick = false;
  static const lifetime = Duration(days: 7);

  void close() {
    _closed = true;
    _timer?.cancel();
  }

  /// Caller has stopped and joined the ordinary actor before taking this copy.
  /// Journal first, then erase. Startup rolls forward an interrupted erasure.
  Future<bool> prepare(String binding, Map<String, dynamic> route) async {
    final source = storeFor(binding);
    final state = await source.readSnapshot();
    // Older app versions negotiated leave but did not persist its capability.
    // Unknown is retryable; only a saved negative decision is unsupported.
    if (state['membershipLeaveSupported'] == false ||
        state['mode'] != 'e2e_v1' ||
        state['list'] == null ||
        state['appScope'] == null) {
      return false;
    }
    final authority = await source
        .related(ProtocolRecord.authority)
        .readSnapshot();
    if (authority['ownerSeed'] != null) return false;
    final endpoint = authority['endpoint'] as String;
    final list = protocolMap(state['list']);
    final body = protocolMap(list['body']);
    final payload = {
      'kind': 'app_v3',
      'operation': 'membership_leave',
      'request_id': hex(randomBytes(16)),
      'scope': protocolMap(state['appScope']),
      'body': {'endpoint': endpoint},
      'preview': null,
    };
    var bucket = 1024;
    while (bucket < canonical(payload).length + 4) {
      bucket *= 2;
    }
    final created = now();
    final row = <String, dynamic>{
      'binding': binding,
      'endpoint': endpoint,
      'signing': authority['signing'],
      'operationId': hex(randomBytes(16)),
      'url': route['url'],
      'routing': route['routing'],
      'epoch': body['epoch'],
      'expires': created + lifetime.inMilliseconds,
      'next': created,
      'attempts': 0,
      'erased': false,
      // Only public recipient keys and a content-free leave payload survive.
      'list': list,
      'payload': payload,
      'lower': (state['acked']?[body['connector']['id']] as int? ?? 0) + 1,
      // There is no legal successor above the protocol's safe-integer ceiling.
      'upper': (state['sendThrough'] as int? ?? 0) < 9007199254740991
          ? (state['sendThrough'] as int? ?? 0) + 1
          : 9007199254740991,
    };
    final header = <String, dynamic>{
      'v': 1,
      'mode': 'e2e_v1',
      'binding': binding,
      'epoch': body['epoch'],
      'sender': endpoint,
      'seq': row['lower'],
      'id': hex(randomBytes(16)),
      'time': created,
      'notify_class': 'silent',
      'bucket': bucket,
      'nonce': hex(randomBytes(12)),
      'recipients': [
        {'id': body['connector']['id'], 'key_id': body['connector']['key_id']},
      ],
    };
    row['wire'] = hex(
      canonical(
        await buildEnvelope(
          header,
          payload,
          list,
          (bytes) => _sign(row, bytes),
        ),
      ),
    );
    await journal.transaction((s) async {
      final rows = protocolMap(s['rows'] ?? <String, dynamic>{});
      // Retrying local removal must preserve the original identity and expiry.
      rows.putIfAbsent(endpoint, () => row);
      s['rows'] = rows;
    });
    // Expiry must keep running even if the local retirement owner fails.
    kick();
    return true;
  }

  /// Reconcile an interrupted intent write before offering a destructive retry.
  Future<bool> hasIntent(String binding) async {
    final record = await journal.readRecord();
    return protocolMap(
      record.snapshot?['rows'] ?? <String, dynamic>{},
    ).values.any((raw) => protocolMap(raw)['binding'] == binding);
  }

  Future<Signature> _sign(Map<String, dynamic> row, List<int> bytes) async {
    journal.requireCurrent();
    if (!journal.isCurrentGeneration) protocolFail('recovery_blocked');
    if (_closed || now() >= row['expires']) protocolFail('forbidden');
    final pair = await Ed25519().newKeyPairFromSeed(
      base64Decode(row['signing']),
    );
    try {
      return await Ed25519().sign(bytes, keyPair: pair);
    } finally {
      pair.destroy();
    }
  }

  /// Also runs when there are no remaining gateway routes. No network is joined
  /// by removal or startup; only local recovery precedes runtime admission.
  Future<void> resume() async {
    if (_closed) return;
    // Network authority expiry is independent of local roll-forward success.
    kick();
    final rows = await journal.transaction(
      (s) async => protocolMap(s['rows'] ?? <String, dynamic>{}),
    );
    for (final raw in rows.values) {
      final row = protocolMap(raw);
      final binding = row['binding'] as String;
      final authority = await storeFor(
        binding,
      ).related(ProtocolRecord.authority).readRecord();
      if (authority.snapshot?['endpoint'] == row['endpoint']) {
        await eraseLocal(binding);
      }
    }
    await locallyErased();
  }

  /// This second commit prevents terminal network answers from erasing the
  /// only roll-forward intent while original content authority still exists.
  Future<void> locallyErased([String? binding]) async {
    await journal.transaction((s) async {
      final rows = protocolMap(s['rows'] ?? <String, dynamic>{});
      for (final raw in rows.values) {
        final row = protocolMap(raw);
        if (binding == null || row['binding'] == binding) row['erased'] = true;
      }
      s['rows'] = rows;
    });
    kick();
  }

  Future<void> get settled => _running ?? Future<void>.value();

  void kick() {
    if (_closed) return;
    _pendingKick = true;
    if (_running != null) return;
    _timer?.cancel();
    _running = _drainPending();
    unawaited(_running);
  }

  Future<void> _drainPending() async {
    try {
      do {
        _pendingKick = false;
        _timer?.cancel();
        await _drain();
      } while (!_closed && _pendingKick);
    } finally {
      _running = null;
    }
  }

  Future<void> _drain() async {
    var wake = now() + const Duration(minutes: 1).inMilliseconds;
    var schedule = true;
    try {
      final expiredAuthority = <String>{};
      final rows = await journal.transaction((s) async {
        final rows = protocolMap(s['rows'] ?? <String, dynamic>{});
        // Expire all leave seeds before any enrollment read: one unreadable
        // binding must not retain another binding's network authority.
        for (final entry in rows.entries) {
          final row = protocolMap(entry.value);
          if (now() >= row['expires'] && row.containsKey('signing')) {
            row.remove('signing');
            expiredAuthority.add(entry.key);
          }
        }
        if (expiredAuthority.isNotEmpty) s['rows'] = rows;
        return rows;
      });
      var remainingRows = rows.length;
      for (final entry in rows.entries) {
        if (_closed) return;
        final row = protocolMap(entry.value);
        final expires = row['expires'] as int;
        if (expires > now() && expires < wake) wake = expires;
        // Once stripped, authority stays expired even if the clock moves back.
        final expired = now() >= expires || !row.containsKey('signing');
        // Network authority expires independently of local retirement. Preserve
        // the intent until erasure succeeds, even if authority reads fail.
        if (expiredAuthority.contains(entry.key)) {
          AppLogger.instance.event(
            LogEvents.apiE2eBindingRemovalDegraded,
            fields: {
              'stage': LogValue.token('departure_retry'),
              'binding': LogValue.ref(LogRef.gateway(row['binding'])),
              'requestId': LogValue.ref(LogRef.opaque(row['operationId'])),
              'state': LogValue.token('expired'),
            },
          );
        }
        if (row['erased'] != true) {
          final authority = await storeFor(
            row['binding'],
          ).related(ProtocolRecord.authority).readRecord();
          // A failed readiness write can be recovered without ever mutating
          // an enrollment from a network worker. Original keys still present
          // require the local roll-forward owner instead.
          if (authority.snapshot?['endpoint'] == row['endpoint']) continue;
          row['erased'] = true;
        }
        if (!expired && now() < row['next']) continue;
        final watch = Stopwatch()..start();
        AppLogger.instance.event(
          LogEvents.apiE2eBindingRemovalStarted,
          fields: {
            'stage': LogValue.token('departure_retry'),
            'requestId': LogValue.ref(LogRef.opaque(row['operationId'])),
            'binding': LogValue.ref(LogRef.gateway(row['binding'])),
          },
        );
        var terminal = expired;
        var reason = expired ? 'expired' : 'unknown';
        Object? failure;
        if (!expired) {
          try {
            reason = await _attempt(row);
            terminal = const {
              'device_not_member',
              'binding_gone',
              'sequence_gap',
            }.contains(reason);
          } on Object catch (error) {
            failure = error;
            reason =
                error is MailboxAuthException &&
                    error.reason == 'device_not_member'
                ? 'device_not_member'
                : row['routing'] == 'hosted' &&
                      error is WebSocketException &&
                      error.httpStatusCode == 410
                ? 'binding_gone'
                : 'unknown';
            terminal = reason != 'unknown';
          }
        }
        if (_closed) return;
        if (!terminal && now() >= expires) {
          terminal = true;
          reason = 'expired';
        }
        if (terminal) remainingRows--;
        await journal.transaction((s) async {
          final current = protocolMap(s['rows'] ?? <String, dynamic>{});
          // Only this exact departure is ever mutated; enrollment stores are
          // never touched by a network completion, including late callbacks.
          if (current[entry.key]?['wire'] != row['wire']) return;
          if (terminal || now() >= row['expires']) {
            current.remove(entry.key);
          } else {
            final attempts = (row['attempts'] as int) + 1;
            row['attempts'] = attempts;
            final delay = Duration(
              minutes: 1 << (attempts > 10 ? 10 : attempts - 1),
            );
            row['next'] = now() + delay.inMilliseconds;
            current[entry.key] = row;
          }
          s['rows'] = current;
        });
        AppLogger.instance.event(
          terminal
              ? LogEvents.apiE2eBindingRemovalOk
              : LogEvents.apiE2eBindingRemovalDegraded,
          fields: {
            'stage': LogValue.token('departure_retry'),
            'binding': LogValue.ref(LogRef.gateway(row['binding'])),
            'requestId': LogValue.ref(LogRef.opaque(row['operationId'])),
            'state': LogValue.token(reason),
            'scope': LogValue.token('here_only'),
            'durationMs': LogValue.elapsed(watch.elapsed),
            if (failure != null) ...{
              'errorRuntimeType': LogValue.errorType(failure),
              'errorCode': LogValue.errorCode(
                AppErrorCode.e2eBindingRemovalFailed,
              ),
            },
          },
        );
      }
      schedule = remainingRows > 0;
    } on Object catch (error) {
      // This owner reports storage and scheduling failures; retry remains local.
      AppLogger.instance.event(
        LogEvents.apiE2eBindingRemovalFailed,
        fields: {
          'stage': LogValue.token('departure_journal'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eBindingRemovalFailed),
        },
      );
    } finally {
      if (!_closed && schedule) {
        final remaining = wake - now();
        _timer = Timer(
          Duration(milliseconds: remaining < 0 ? 0 : remaining),
          kick,
        );
      }
    }
  }

  /// For a fresh ID, the existing authenticated refusals bracket relay+1:
  /// conflict => seq <= relay; gap => seq > relay+1. Only a Stored may accept
  /// a candidate. Refused candidates never consumed a stream position or ID.
  Future<bool> _correctSequence(Map<String, dynamic> row, String code) async {
    // Pre-fix journals lack public resealing metadata. Their authority cannot
    // safely reconstruct a different leave after content erasure.
    if (row['list'] == null || row['payload'] == null) return false;
    final oldWire = row['wire'];
    final envelope = protocolMap(parseCanonical(unhex(oldWire)));
    final header = protocolMap(envelope['header']);
    final seq = header['seq'] as int;
    final lower = code == 'idempotency_conflict'
        ? seq + 1
        : row['lower'] as int;
    final allocatedUpper = code == 'sequence_gap'
        ? seq - 1
        : row['upper'] as int;
    // Older journals may have allocated+1 above the legal wire ceiling.
    final upper = allocatedUpper > 9007199254740991
        ? 9007199254740991
        : allocatedUpper;
    // Contradicts the durable recipient ACK or the joined actor's allocation
    // ceiling. Recovery requires an epoch transition, not more signatures.
    if (lower > upper) return false;
    header.addAll({
      'seq': lower + ((upper - lower) ~/ 2),
      'id': hex(randomBytes(16)),
      'nonce': hex(randomBytes(12)),
      'time': now(),
    });
    final corrected = <String, dynamic>{
      ...row,
      'lower': lower,
      'upper': upper,
      'wire': hex(
        canonical(
          await buildEnvelope(
            header,
            row['payload'],
            protocolMap(row['list']),
            (bytes) => _sign(row, bytes),
          ),
        ),
      ),
    };
    // Commit exact bytes BEFORE publishing: timeout/crash retries this envelope,
    // with the same ID, nonce and signature, even if Stored was lost.
    await journal.transaction((s) async {
      final rows = protocolMap(s['rows']);
      if (rows[row['endpoint']]?['wire'] != oldWire) {
        protocolFail('recovery_blocked');
      }
      rows[row['endpoint']] = corrected;
      s['rows'] = rows;
    });
    row.addAll(corrected);
    AppLogger.instance.event(
      LogEvents.apiE2eBindingRemovalDegraded,
      fields: {
        'stage': LogValue.token('departure_sequence'),
        'binding': LogValue.ref(LogRef.gateway(row['binding'])),
        'requestId': LogValue.ref(LogRef.opaque(row['operationId'])),
        'state': LogValue.token(code),
      },
    );
    return true;
  }

  Future<String> _attempt(Map<String, dynamic> row) async {
    HermesMailboxSession? socket;
    var abandoned = false;
    try {
      return await bounded(
        () async {
          final opened = await connect(
            url: row['url'],
            binding: row['binding'],
            endpoint: row['endpoint'],
            sign: (bytes) => _sign(row, bytes),
            epoch: row['epoch'],
            routing: row['routing'],
          );
          socket = opened;
          if (abandoned || _closed || now() >= row['expires']) {
            await _close(opened);
            return 'unknown';
          }
          journal.requireCurrent();
          if (!journal.isCurrentGeneration) protocolFail('recovery_blocked');
          await opened.publish(unhex(row['wire']));
          // Encrypted fetch/result envelopes are never requested or opened.
          for (var i = 0; i < 64; i++) {
            final frame = await opened.next();
            if (abandoned || _closed) return 'unknown';
            if (frame['type'] == 'error') {
              exact(frame, ['type', 'code']);
              final code = frame['code'];
              if (code == 'sequence_gap' || code == 'idempotency_conflict') {
                if (!await _correctSequence(row, code as String)) {
                  return 'sequence_gap';
                }
                if (abandoned || _closed || now() >= row['expires']) {
                  return 'unknown';
                }
                await opened.publish(unhex(row['wire']));
                continue;
              }
              return code == 'device_not_member' ? code as String : 'unknown';
            }
            if (frame['type'] == 'stored') return 'unknown';
          }
          return 'unknown';
        }(),
        within:
            Duration(milliseconds: (row['expires'] as int) - now()) < deadline
            ? Duration(milliseconds: (row['expires'] as int) - now())
            : deadline,
        onTimeout: LogEvents.apiE2eBindingRemovalTimedOut,
        fields: {'stage': LogValue.token('departure_retry')},
      );
    } finally {
      abandoned = true;
      // Late connection completion also owns its socket and closes it below.
      if (socket != null) await _close(socket!);
    }
  }

  Future<void> _close(HermesMailboxSession socket) async {
    try {
      await bounded(
        socket.close(),
        within: const Duration(seconds: 2),
        onTimeout: LogEvents.apiE2eBindingRemovalTimedOut,
        fields: {'stage': LogValue.token('departure_close')},
      );
    } on Object catch (error) {
      // Cleanup cannot revoke an already observed terminal refusal.
      AppLogger.instance.event(
        LogEvents.apiE2eBindingRemovalDegraded,
        fields: {
          'stage': LogValue.token('departure_close'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.e2eBindingRemovalFailed),
        },
      );
    }
  }
}
