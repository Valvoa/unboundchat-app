// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'dart:async' show TimeoutException;

import '../../../core/errors/exceptions.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../services/byoc/byoc_models.dart';

import '../../../services/byoc/boot_pairing_log.dart';
import '../../../services/byoc/boot_pairing_coordinator.dart';
import '../../../services/byoc/boot_pairing_diagnostics.dart';
import '../../../services/e2e/protocol/protocol.dart';
import '../../../services/e2e/protocol/boot_pairing_window.dart';
import '../../../services/e2e/manual_pairing_clock.dart';
import '../domain/boot_pairing_protocol.dart';

/// Foreground BYOC authority. Its protected record fences cloned VM races.
final class BootPairingActions implements ByocBootPairingOwner {
  BootPairingActions({
    required this.store,
    required this.keys,
    required this.now,
    this.relayNow,
    ManualPairingClock? clock,
  }) : _liveClock = clock ?? ManualPairingClock(wallNow: now);
  final SecureProtocolStore store;
  final BindingKeys keys;

  /// Wire timestamps use wall/relay time. Only this owner's original setup
  /// lifetime advances from one wall epoch, including exact-transcript checks.
  final int Function() now;
  final ManualPairingClock _liveClock;
  final int? Function(String url)? relayNow;
  static const _pollValidityMs = 30000;
  int _pollOffsetSeconds = 0;
  int _pollFailures = 0;
  String? _pollStreakCode;

  /// Failed polls of this setup, for its terminal event.
  int get pollFailures => _pollFailures;

  /// A successful poll ends the current failure streak.
  void recordPollSuccess() => _pollStreakCode = null;

  /// Reports only clock deltas and fixed categories, never proof/body values.
  /// An offline wait fails every poll interval; only the first failure of a
  /// streak, or a changed code, reaches telemetry. Repeats stay local.
  void logPollFailure(Object error) {
    final code = error is LoggableError
        ? error.errorCode
        : AppErrorCode.byocUnknown;
    final repeat = _pollStreakCode == code;
    _pollStreakCode = code;
    _pollFailures++;
    AppLogger.instance.event(
      repeat
          ? LogEvents.apiHermesPathObserved
          : error is TimeoutException ||
                error is ByocException && error.timedOut
          ? LogEvents.apiHermesConnectTimedOut
          : LogEvents.apiBootMailboxFailed,
      fields: {
        ...?BootPairingDiagnostics.current?.fields,
        'operation': LogValue.token('boot_poll'),
        'pollFailures': LogValue.count(_pollFailures),
        'clockOffsetSeconds': LogValue.number(_pollOffsetSeconds),
        'proofValiditySeconds': LogValue.count(_pollValidityMs ~/ 1000),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(code),
        if (bootRelayError(error) case final relayError?)
          'relayError': LogValue.token(relayError),
      },
    );
  }

  @override
  Future<Map<String, dynamic>> prepare({
    required String operationId,
    required String url,
    required String provider,
  }) async {
    bootPairingLog('boot_prepare', 'started');
    try {
      await _sweep();
      final device = await keys.create(owner: true, admin: true);
      final owner = await keys.ownerPublicKey();
      if (owner == null) protocolFail('untrusted_signer');
      final input = await store.transaction((s) async {
        if (s['list'] != null) protocolFail('pair_used');
        if (s['boot'] == null) {
          final issued = _liveClock.now();
          // Clipboard delivery has its own ten-minute capability limit. Only
          // provider-backed setup needs time for cloud creation and install.
          final window = provider == 'manual'
              ? const Duration(minutes: 10)
              : bootPairingWindow;
          final setup = <String, dynamic>{
            'extension': 'boot_pairing_v1',
            'mode': 'e2e_v1',
            'url': url,
            'operation_id': operationId,
            'binding': store.binding,
            'pair_id': hex(randomBytes(16)),
            'issued': issued,
            'expires': issued + window.inMilliseconds,
            'owner_key': owner,
            'device': device,
            'device_nonce': hex(randomBytes(32)),
            'provider': provider,
          };
          checkBootSetup(setup, _liveClock.now());
          s['boot'] = {
            'setup': setup,
            'secret': hex(randomBytes(32)),
            'state': 'pending',
            'setup_signature': hex(
              (await keys.sign([
                ...domain('boot-setup'),
                ...canonical(setup),
              ])).bytes,
            ),
          };
        }
        final b = protocolMap(s['boot']), setup = protocolMap(b['setup']);
        checkBootSetup(setup, _liveClock.now());
        if (setup['operation_id'] != operationId ||
            setup['url'] != url ||
            setup['provider'] != provider ||
            b['state'] != 'pending' ||
            b['secret'] == null) {
          protocolFail('pair_used');
        }
        return {
          'setup': setup,
          'setup_signature': b['setup_signature'],
          'secret': b['secret'],
        };
      });
      bootPairingLog('boot_prepare', 'ok');
      return input;
    } on Object catch (error) {
      bootPairingLog('boot_prepare', 'failed', error: error);
      rethrow;
    }
  }

  Future<void> _sweep() async {
    var expired = false;
    await store.transaction((s) async {
      final b = s['boot'];
      if (b == null || b['state'] == 'paired' || b['secret'] == null) return;
      if (_liveClock.now() >= b['setup']['expires']) {
        b.remove('secret');
        b['state'] = 'expired';
        expired = true;
      }
    });
    if (expired) bootPairingLog('boot_cleanup', 'expired');
  }

  @override
  Future<Map<String, dynamic>> pending() async {
    await _sweep();
    final s = await store.readSnapshot();
    final b = protocolMap(s['boot']);
    if (b['state'] == 'expired' && b['selected'] == null) {
      protocolFail('pair_expired');
    }
    if (b['state'] == 'cancelled') protocolFail('pair_used');
    if (!['paired', 'expired'].contains(b['state'])) {
      checkBootSetup(protocolMap(b['setup']), _liveClock.now());
    }
    return b;
  }

  @override
  Future<Map<String, dynamic>> serverChallenge(String serverId) async {
    final b = await pending();
    final body = {
      'setup_hash': hex(await sha256(canonical(b['setup']))),
      'server_id': serverId,
    };
    return {
      ...body,
      'signature': hex(
        (await keys.sign([...domain('boot-server'), ...canonical(body)])).bytes,
      ),
    };
  }

  @override
  Future<Map<String, dynamic>> select(
    Map<String, dynamic> envelope,
    String serverId,
  ) async {
    bootPairingLog('boot_select', 'started');
    try {
      final saved = await pending();
      final setup = protocolMap(saved['setup']);
      // pending also serves committed receipt recovery after cleanup. Selecting
      // a candidate still needs a live capability before reading its secret.
      checkBootSetup(setup, _liveClock.now());
      final proof = await _candidate(envelope, setup, saved, serverId);
      final t = protocolMap(proof['transcript']);
      final hash = hex(await sha256(canonical(t)));
      // Commit the first choice before constructing or releasing owner consent.
      await store.transaction((s) async {
        final b = protocolMap(s['boot']);
        checkBootSetup(protocolMap(b['setup']), _liveClock.now());
        if (b['state'] == 'cancelled' ||
            b['secret'] == null ||
            b['selected'] != null && b['selected'] != hash) {
          protocolFail('pair_used');
        }
        b['selected'] = hash;
        b['proof'] = proof;
        b['state'] = 'selected';
      });
      final result = await store.transaction((s) async {
        final b = protocolMap(s['boot']);
        checkBootSetup(protocolMap(b['setup']), _liveClock.now());
        if (b['selected'] != hash ||
            b['secret'] == null ||
            b['state'] != 'selected') {
          protocolFail('pair_used');
        }
        if (b['selection'] != null) return protocolMap(b['selection']);
        final body = bootListBody(t);
        final signed = {'body': body, 'signer': 'owner'};
        final list = {
          ...signed,
          'signature': hex(
            (await keys.sign([
              ...domain('device-list'),
              ...canonical(signed),
            ], owner: true)).bytes,
          ),
        };
        final secret = Uint8List.fromList(unhex(b['secret']));
        late Map<String, dynamic> derived;
        try {
          derived = await bootProofs(t, secret, _liveClock.now());
        } finally {
          secret.fillRange(0, secret.length, 0);
        }
        final commit = {
          ...proof,
          'device_proof': derived['device_proof'],
          'device_signature': hex(
            (await keys.sign([
              ...domain('boot-transcript'),
              ...canonical(t),
            ])).bytes,
          ),
          'list': list,
        };
        final sealed = await _seal('commit', commit, t);
        final selection = {
          'connector': t['connector'],
          'transcript_hash': hash,
          'envelope': sealed,
        };
        b['selection'] = {
          ...selection,
          'signature': hex(
            (await keys.sign([
              ...domain('boot-select'),
              ...canonical(selection),
            ])).bytes,
          ),
        };
        b['list'] = list;
        return protocolMap(b['selection']);
      });
      bootPairingLog('boot_select', 'ok');
      return result;
    } on Object catch (error) {
      bootPairingLog('boot_select', 'failed', error: error);
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _candidate(
    Map<String, dynamic> envelope,
    Map<String, dynamic> setup,
    Map<String, dynamic> saved,
    String serverId,
  ) async {
    // Key-store failures stay fatal. Only untrusted wire/decrypt/proof errors
    // become rejections, before any owner choice or commit is persisted.
    final recipient = await keys.recipient();
    try {
      final proof = await openBootAnnouncement(envelope, setup, recipient);
      final t = protocolMap(proof['transcript']);
      if (canonicalString(t['setup']) != canonicalString(setup) ||
          t['server_id'] != serverId) {
        protocolFail('untrusted_signer');
      }
      final secret = Uint8List.fromList(unhex(saved['secret']));
      try {
        await verifyBootProof(proof, secret, _liveClock.now());
      } finally {
        secret.fillRange(0, secret.length, 0);
      }
      return proof;
    } on FormatException {
      // select logs this fixed code; arbitrary input never reaches telemetry.
      throw const FormatException('candidate_rejected');
    }
  }

  @override
  Future<Map<String, dynamic>> rejectProof(
    Map<String, dynamic> candidate,
  ) async {
    final body = {'candidate_hash': hex(await sha256(canonical(candidate)))};
    return {
      ...body,
      'signature': hex(
        (await keys.sign([...domain('boot-reject'), ...canonical(body)])).bytes,
      ),
    };
  }

  Future<Map<String, dynamic>> _seal(
    String operation,
    Map<String, dynamic> body,
    Map<String, dynamic> t,
  ) async {
    final payload = {
      'kind': 'boot_pairing_v1',
      'operation': operation,
      'body': body,
    };
    var bucket = 1024;
    while (bucket < canonical(payload).length + 4) {
      bucket *= 2;
    }
    if (bucket > 65536) protocolFail('limit_exceeded');
    return buildEnvelope(
      {
        'v': 1,
        'mode': 'e2e_v1',
        'binding': store.binding,
        'epoch': 1,
        'sender': t['setup']['device']['id'],
        'seq': 1,
        'id': hex(randomBytes(16)),
        'time': now(),
        'notify_class': 'silent',
        'bucket': bucket,
        'nonce': hex(randomBytes(12)),
        'recipients': [
          {'id': t['connector']['id'], 'key_id': t['connector']['key_id']},
        ],
      },
      payload,
      {'body': bootListBody(t)},
      keys.sign,
    );
  }

  @override
  Future<void> finish(Map<String, dynamic> envelope) async {
    bootPairingLog('boot_finish', 'started');
    try {
      await store.transaction((s) async {
        final b = protocolMap(s['boot']);
        if (b['state'] == 'cancelled' || b['selected'] == null) {
          protocolFail('pair_used');
        }
        // Exact committed retry is legal after expiry. A new result is not.
        if (!['paired', 'expired', 'selected'].contains(b['state'])) {
          protocolFail('pair_used');
        }
        final t = protocolMap(b['proof']['transcript']);
        final h = protocolMap(envelope['header']);
        if (h['seq'] != 1 ||
            h['epoch'] != 1 ||
            h['bucket'] is! int ||
            h['bucket'] > 65536 ||
            h['notify_class'] != 'silent') {
          protocolFail('invalid_shape');
        }
        final p = protocolMap(
          await openEnvelope(
            envelope,
            t['setup']['device']['id'],
            await keys.recipient(),
            {'body': bootListBody(t)},
          ),
        );
        exact(p, ['kind', 'operation', 'body']);
        exact(p['body'], ['transcript_hash', 'list']);
        if (p['kind'] != 'boot_pairing_v1' ||
            p['operation'] != 'result' ||
            p['body']['transcript_hash'] != b['selected'] ||
            canonicalString(p['body']['list']) != canonicalString(b['list'])) {
          protocolFail('untrusted_signer');
        }
        await pinDeviceList(
          s,
          protocolMap(p['body']['list']),
          t['setup']['owner_key'],
        );
        b['state'] = 'paired';
        b.remove('secret');
        b['receipt'] = p['body'];
      });
      bootPairingLog('boot_finish', 'ok');
    } on Object catch (error) {
      bootPairingLog('boot_finish', 'failed', error: error);
      rethrow;
    }
  }

  @override
  Future<Map<String, dynamic>> pollProof() async {
    final b = await pending(), setup = protocolMap(b['setup']);
    final wallNow = now();
    final proofNow = relayNow?.call(setup['url'] as String) ?? wallNow;
    _pollOffsetSeconds = (proofNow - wallNow) ~/ 1000;
    final expires = proofNow + _pollValidityMs;
    final body = {'endpoint': setup['device']['id'], 'expires': expires};
    return {
      ...body,
      'signature': hex(
        (await keys.sign([...domain('boot-poll'), ...canonical(body)])).bytes,
      ),
    };
  }

  @override
  Future<Map<String, dynamic>> cancelProof() async {
    final state = await store.readSnapshot();
    final body = {'pair_id': state['boot']['setup']['pair_id']};
    return {
      'signature': hex(
        (await keys.sign([...domain('boot-cancel'), ...canonical(body)])).bytes,
      ),
    };
  }

  @override
  Future<void> retire() async {
    bootPairingLog('boot_retire', 'started');
    try {
      await store.transaction((s) async {
        final b = protocolMap(s['boot']);
        if (b['state'] == 'paired') return;
        b.remove('secret');
        b['state'] = 'cancelled';
      });
      bootPairingLog('boot_retire', 'ok');
    } on Object catch (error) {
      bootPairingLog('boot_retire', 'failed', error: error);
      rethrow;
    }
  }
}

/// Both cloud and manual setup use this boundary, including HTTP timeouts.
BootMailboxRequest diagnoseBootPolls(
  BootMailboxRequest request,
  BootPairingActions? Function(String binding) ownerForBinding,
) => (url, binding, operation, body) async {
  try {
    final result = await request(url, binding, operation, body);
    if (operation == 'poll') ownerForBinding(binding)?.recordPollSuccess();
    return result;
  } on Object catch (error) {
    if (operation == 'poll') ownerForBinding(binding)?.logPollFailure(error);
    rethrow;
  }
};
